import AVFoundation
import XCTest
@testable import VoiceCore
import VoiceHubControl

/// WP-D2: the dictation/history/jobs/read-aloud control commands and the
/// doctor report. Pure parts only: no microphone, no macOS approvals, no live
/// `VoiceAppState` (its init touches the real app's state).
final class DictationControlTests: XCTestCase {

    private func job(_ state: DictationJobState = .queued, transcript: String? = nil,
                     target: String = "TextEdit", insertion: String = DictationInsertionMode.paste,
                     error: String? = nil, held: Bool = false) -> DictationJob {
        var job = DictationJob(
            id: UUID(), state: state, audioPath: "/tmp/never-used.wav", nativePath: nil,
            model: .largeV3, language: "en", targetPID: nil, targetName: target,
            targetBundleID: nil, insertionMode: insertion,
            createdAt: Date(timeIntervalSince1970: 1_790_000_000),
            transcript: transcript, error: error, canceller: TranscriptionCanceller())
        job.needsManualInsert = held
        return job
    }

    private func entries(_ texts: [String]) -> [TranscriptEntry] {
        texts.enumerated().map { offset, text in
            TranscriptEntry(text: text, date: Date(timeIntervalSince1970: 1_790_000_000 - Double(offset) * 60))
        }
    }

    // MARK: - Ready path

    func testReadyPolicyDeliversPasteJobsAndKeepsNoneJobsInHistory() {
        XCTAssertEqual(DictationReadyPolicy.plan(insertionMode: "paste", autoCopy: false),
                       .init(copyToClipboard: false, deliver: true))
        XCTAssertEqual(DictationReadyPolicy.plan(insertionMode: "paste", autoCopy: true),
                       .init(copyToClipboard: true, deliver: true))
        XCTAssertEqual(DictationReadyPolicy.plan(insertionMode: "none", autoCopy: false),
                       .init(copyToClipboard: false, deliver: false))
        XCTAssertEqual(DictationReadyPolicy.plan(insertionMode: "none", autoCopy: true),
                       .init(copyToClipboard: true, deliver: false))
    }

    func testUnknownInsertionModeKeepsTodaysDelivery() {
        XCTAssertTrue(DictationReadyPolicy.plan(insertionMode: "accessibility", autoCopy: false).deliver)
        XCTAssertTrue(DictationReadyPolicy.plan(insertionMode: "", autoCopy: false).deliver)
    }

    func testInsertionModeWireValuesAndManifestRoundTrip() throws {
        XCTAssertEqual(DictationInsertionMode.paste, "paste")
        XCTAssertEqual(DictationInsertionMode.none, "none")
        // A history-only job keeps its mode across a restart (the manifest).
        let original = job(.queued, target: "", insertion: DictationInsertionMode.none)
        let data = try JSONEncoder().encode(original.snapshot)
        let decoded = try JSONDecoder().decode(DictationJobSnapshot.self, from: data)
        XCTAssertEqual(decoded.insertionMode, "none")
        XCTAssertEqual(decoded.recoveredState, .queued)
    }

    func testAutoDeliverySkipsHeldAndInFlightJobs() {
        let deferred = job(.ready, transcript: "held while the mic was busy")
        let delivering = job(.ready, transcript: "being pasted right now")
        let held = job(.ready, transcript: "waiting for Insert", held: true)
        let queued = job(.queued)
        let failed = job(.failed, error: "No transcription returned.")
        let jobs = [deferred, delivering, held, queued, failed]

        XCTAssertEqual(DictationLifecycle.autoDeliverable(jobs, inFlight: []).map(\.id), [deferred.id, delivering.id])
        // A recording that ends (or a cancel) while a delivery or Insert is
        // still running must not start a second paste of the same text.
        XCTAssertEqual(DictationLifecycle.autoDeliverable(jobs, inFlight: [delivering.id]).map(\.id), [deferred.id])
        XCTAssertTrue(DictationLifecycle.autoDeliverable(jobs, inFlight: [deferred.id, delivering.id]).isEmpty)
    }

    func testRecoveredHistoryOnlyTranscriptGoesToRecentNotInsert() {
        func snapshot(_ insertion: String, transcript: String?) -> DictationJobSnapshot {
            job(.ready, transcript: transcript, target: insertion == DictationInsertionMode.none ? "" : "Notes",
                insertion: insertion).snapshot
        }
        XCTAssertTrue(DictationRecovery.finishesIntoHistory(snapshot(DictationInsertionMode.none, transcript: "done")))
        XCTAssertFalse(DictationRecovery.finishesIntoHistory(snapshot(DictationInsertionMode.none, transcript: nil)),
                       "not transcribed yet: it is transcribed again, still history-only")
        XCTAssertFalse(DictationRecovery.finishesIntoHistory(snapshot(DictationInsertionMode.paste, transcript: "done")),
                       "a shortcut dictation still comes back held for Insert")
    }

    func testInsertionOutcomeMapsToJobOutcome() {
        XCTAssertEqual(DictationJobOutcome(.insertedViaAX), .delivered(.inserted))
        XCTAssertEqual(DictationJobOutcome(.pastedViaClipboard("Pasted via System Events")), .delivered(.pasted))
        XCTAssertEqual(DictationJobOutcome(.copiedOnly), .delivered(.copied))
        XCTAssertEqual(DictationJobOutcome(.needsManualInsert(reason: "Safari isn't in front")),
                       .held(reason: "Safari isn't in front"))
    }

    // MARK: - Job watchers

    func testWatcherSeesStatesThenOneOutcome() {
        let watchers = DictationJobWatchers()
        let id = UUID()
        var states: [DictationJobState] = []
        var reports: [DictationJobReport] = []
        watchers.watch(id, onState: { states.append($0) }, onOutcome: { reports.append($0) })
        XCTAssertTrue(watchers.isWatching(id))

        watchers.stateChanged(id, to: .transcribing)
        watchers.stateChanged(id, to: .ready)
        let report = DictationJobReport(id: id, outcome: .delivered(.none), transcript: "hello")
        watchers.finished(report)
        // One-shot: a second report (e.g. a later Insert) reaches nobody.
        watchers.finished(DictationJobReport(id: id, outcome: .cancelled, transcript: nil))
        watchers.stateChanged(id, to: .queued)

        XCTAssertEqual(states, [.transcribing, .ready])
        XCTAssertEqual(reports, [report])
        XCTAssertFalse(watchers.isWatching(id))
    }

    func testWatchersAreKeyedByJob() {
        let watchers = DictationJobWatchers()
        let mine = UUID()
        let other = UUID()
        var outcomes: [DictationJobOutcome] = []
        watchers.watch(mine, onOutcome: { outcomes.append($0.outcome) })
        watchers.watch(mine, onOutcome: { outcomes.append($0.outcome) })
        watchers.finished(DictationJobReport(id: other, outcome: .noSpeech, transcript: nil))
        XCTAssertTrue(outcomes.isEmpty)
        watchers.finished(DictationJobReport(id: mine, outcome: .failed(message: "No transcription returned."),
                                             transcript: nil))
        XCTAssertEqual(outcomes, [.failed(message: "No transcription returned."),
                                  .failed(message: "No transcription returned.")])
    }

    // MARK: - jobs.list

    func testJobJSONHasTheSpecShapeAndNeverTheTranscript() throws {
        let transcriptText = "the transcript must stay out of jobs list"
        let held = job(.ready, transcript: transcriptText, target: "Safari", error: "Transcript ready", held: true)
        let value = DictationControlJSON.job(held, retryable: false)
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(Set(object.keys), ["id", "state", "created_at", "target", "needs_insert", "retryable",
                                          "error", "chars", "insertion"])
        XCTAssertEqual(object["id"], .string(held.id.uuidString.lowercased()))
        XCTAssertEqual(object["state"], "ready")
        XCTAssertEqual(object["created_at"], ControlTime.string(held.createdAt))
        XCTAssertEqual(object["target"], "Safari")
        XCTAssertEqual(object["needs_insert"], true)
        XCTAssertEqual(object["retryable"], false)
        XCTAssertEqual(object["error"], "Transcript ready")
        XCTAssertEqual(object["chars"], .int(transcriptText.count))
        XCTAssertEqual(object["insertion"], "paste")
        XCTAssertFalse(value.encodedString().contains(transcriptText))
    }

    func testQueuedHistoryOnlyJobHasNullsWhereNothingIsKnown() {
        let queued = job(.queued, target: "", insertion: DictationInsertionMode.none)
        let value = DictationControlJSON.job(queued, retryable: false)
        XCTAssertEqual(value["target"], .null)
        XCTAssertEqual(value["chars"], .null)
        XCTAssertEqual(value["error"], .null)
        XCTAssertEqual(value["insertion"], "none")
        XCTAssertEqual(value["needs_insert"], false)
        XCTAssertEqual(queued.displayTarget, "Recent only", "the popover row says where the text goes")
        XCTAssertEqual(job(.queued, target: "").displayTarget, "—")
        XCTAssertEqual(DictationControlJSON.job(job(.failed, error: "No transcription returned."),
                                                retryable: true)["retryable"], true)
    }

    // MARK: - Ids and history lookup

    func testFindIDAcceptsAnyCaseAndUniquePrefixes() throws {
        let a = try XCTUnwrap(UUID(uuidString: "3F9A1C2E-0000-4000-8000-000000000001"))
        let b = try XCTUnwrap(UUID(uuidString: "3F9A77AA-0000-4000-8000-000000000002"))
        let ids = [a, b]
        func find(_ query: String) -> Result<UUID, ControlError> {
            DictationControlJSON.findID(query, in: ids, noun: "job", listHint: "voice-hub jobs list")
        }
        XCTAssertEqual(try find(a.uuidString.lowercased()).get(), a)
        XCTAssertEqual(try find(b.uuidString).get(), b)
        XCTAssertEqual(try find("3f9a1c").get(), a)
        XCTAssertEqual(try find("3F9A7").get(), b)

        func code(_ query: String) -> ControlErrorCode? {
            if case .failure(let error) = find(query) { return error.code }
            return nil
        }
        XCTAssertEqual(code("3f9a"), .invalidArgument, "ambiguous prefix")
        XCTAssertEqual(code("3f9"), .notFound, "prefixes need 4 characters")
        XCTAssertEqual(code("ffffffff"), .notFound)
        XCTAssertEqual(code("  "), .invalidArgument)
    }

    func testHistoryIndexOneIsTheNewest() throws {
        let list = entries(["newest", "middle", "oldest"])
        func find(_ index: JSONValue?, id: String? = nil, defaultIndex: Int? = nil) -> Result<(index: Int, entry: TranscriptEntry), ControlError> {
            DictationControlJSON.findHistoryEntry(index: index, id: id, defaultIndex: defaultIndex, in: list)
        }
        XCTAssertEqual(try find(1).get().entry.text, "newest")
        XCTAssertEqual(try find(3).get().entry.text, "oldest")
        XCTAssertEqual(try find("2").get().entry.text, "middle", "a string of digits is accepted")
        XCTAssertEqual(try find(nil, defaultIndex: 1).get().index, 1, "history copy without a number")
        let byID = try find(nil, id: list[2].id.uuidString.lowercased()).get()
        XCTAssertEqual(byID.index, 3)
        XCTAssertEqual(byID.entry, list[2])

        func code(_ result: Result<(index: Int, entry: TranscriptEntry), ControlError>) -> ControlErrorCode? {
            if case .failure(let error) = result { return error.code }
            return nil
        }
        XCTAssertEqual(code(find(4)), .notFound)
        XCTAssertEqual(code(find(0)), .invalidArgument)
        XCTAssertEqual(code(find(1.5)), .invalidArgument)
        XCTAssertEqual(code(find(nil)), .invalidArgument, "show needs a number or an id")
        XCTAssertEqual(code(DictationControlJSON.findHistoryEntry(index: nil, id: nil, defaultIndex: 1, in: [])),
                       .notFound, "empty history")
    }

    func testHistoryEntryShape() throws {
        let entry = TranscriptEntry(text: "Bonjour à tous", date: Date(timeIntervalSince1970: 1_790_000_000))
        let object = try XCTUnwrap(DictationControlJSON.historyEntry(entry, index: 2).objectValue)
        XCTAssertEqual(object, [
            "index": 2,
            "id": .string(entry.id.uuidString.lowercased()),
            "date": "2026-09-21T14:13:20Z",
            "text": "Bonjour à tous",
            "chars": 14,
            "origin": "unknown",
            "origin_server": .null,
        ])
        let made = TranscriptEntry(text: "Salut", date: Date(timeIntervalSince1970: 1_790_000_000), origin: .server,
                                   originServer: "Studio Linux")
        XCTAssertEqual(DictationControlJSON.historyEntry(made, index: 1)["origin"], "server")
        XCTAssertEqual(DictationControlJSON.historyEntry(made, index: 1)["origin_server"], "Studio Linux")
        let here = TranscriptEntry(text: "Salut", date: Date(timeIntervalSince1970: 1_790_000_000), origin: .thisMac)
        XCTAssertEqual(DictationControlJSON.historyEntry(here, index: 1)["origin_server"], .null)
    }

    func testPositiveIntArgument() {
        XCTAssertEqual(DictationControlJSON.positiveInt(nil, default: 20), 20)
        XCTAssertEqual(DictationControlJSON.positiveInt(.null, default: 20), 20)
        XCTAssertEqual(DictationControlJSON.positiveInt(5, default: 20), 5)
        XCTAssertEqual(DictationControlJSON.positiveInt(" 7", default: 20), 7)
        XCTAssertNil(DictationControlJSON.positiveInt(0, default: 20))
        XCTAssertNil(DictationControlJSON.positiveInt(-3, default: 20))
        XCTAssertNil(DictationControlJSON.positiveInt(2.5, default: 20))
        XCTAssertNil(DictationControlJSON.positiveInt("many", default: 20))
        XCTAssertNil(DictationControlJSON.positiveInt(true, default: 20))
    }

    func testLatestTranscriptPrefersRecentThenLast() {
        XCTAssertEqual(DictationControlJSON.latestTranscript(recent: entries(["a", "b"]), last: "z"), "a")
        XCTAssertEqual(DictationControlJSON.latestTranscript(recent: [], last: "recovered"), "recovered")
        XCTAssertNil(DictationControlJSON.latestTranscript(recent: [], last: "  \n"))
    }

    // MARK: - Results

    func testStopResultForEachOutcome() throws {
        let id = UUID()
        let wire = id.uuidString.lowercased()
        func result(_ outcome: DictationJobOutcome, _ text: String? = "hello world") -> Result<JSONValue, ControlError> {
            DictationControlJSON.stopResult(DictationJobReport(id: id, outcome: outcome, transcript: text))
        }
        XCTAssertEqual(try result(.delivered(.none)).get(),
                       ["job_id": .string(wire), "text": "hello world", "delivery": "none", "reason": nil])
        XCTAssertEqual(try result(.delivered(.inserted)).get()["delivery"], "inserted")
        XCTAssertEqual(try result(.delivered(.pasted)).get()["delivery"], "pasted")
        XCTAssertEqual(try result(.delivered(.copied)).get()["delivery"], "copied")
        let held = try result(.held(reason: "TextEdit isn't in front")).get()
        XCTAssertEqual(held["delivery"], "held")
        XCTAssertEqual(held["reason"], "TextEdit isn't in front")
        XCTAssertEqual(try result(.noSpeech, nil).get(),
                       ["job_id": .string(wire), "text": "", "delivery": "no_speech", "reason": nil])

        guard case .failure(let failed) = result(.failed(message: "No transcription returned."), nil) else {
            return XCTFail("a failed job is a failed command")
        }
        XCTAssertEqual(failed.code, .failed)
        XCTAssertEqual(failed.message, "No transcription returned.")
        XCTAssertEqual(failed.details?["job_id"], .string(wire))
        XCTAssertEqual(failed.hint, "Retry it with: voice-hub jobs retry \(wire)")
        guard case .failure(let cancelled) = result(.cancelled, nil) else {
            return XCTFail("a cancelled job is a failed command")
        }
        XCTAssertEqual(cancelled.code, .failed)
    }

    func testInsertResult() throws {
        XCTAssertEqual(try DictationControlJSON.insertResult(.delivered(.inserted), target: nil).get(),
                       ["outcome": "inserted", "reason": nil])
        XCTAssertEqual(try DictationControlJSON.insertResult(.held(reason: "No text field has focus"),
                                                             target: "Notes").get(),
                       ["outcome": "held", "reason": "No text field has focus", "target": "Notes"])
        XCTAssertEqual(try DictationControlJSON.insertResult(.delivered(.copied), target: "Mail").get()["outcome"],
                       "copied")
        if case .success = DictationControlJSON.insertResult(.cancelled, target: nil) {
            XCTFail("a discarded job can't report an insert")
        }
    }

    func testPlaybackWireNames() {
        XCTAssertEqual(DictationControlJSON.playback(.idle), "idle")
        XCTAssertEqual(DictationControlJSON.playback(.generating), "generating")
        XCTAssertEqual(DictationControlJSON.playback(.playing), "playing")
        XCTAssertEqual(DictationControlJSON.playback(.paused), "paused")
    }

    func testUnknownVoiceListsWhatIsAvailable() {
        let error = DictationControlJSON.unknownVoice("Nobody", available: ["Emma", "River"])
        XCTAssertEqual(error.code, .notFound)
        XCTAssertEqual(error.details?["available"], ["Emma", "River"])
        guard case .failure(let resolved) = DictationControlJSON.resolveKokoroVoice("definitely-not-a-voice") else {
            return XCTFail("an unknown voice must never become another voice")
        }
        XCTAssertEqual(resolved.code, .notFound)
        XCTAssertNotNil(resolved.details?["available"]?.arrayValue)
    }

    // MARK: - dictation.start

    /// Whisper as the app reports it. By default: on, large-v3 selected and
    /// downloaded. `installed` lists every usable model on disk.
    private func whisper(enabled: Bool = true, switchOn: Bool = true, selected: String = "large-v3",
                         installed: [String] = ["large-v3"]) -> WhisperReadiness {
        WhisperReadiness(enabled: enabled, switchOn: switchOn, selectedModel: selected,
                         selectedInstalled: installed.contains(selected), installedModels: installed)
    }

    private func decide(recording: Bool = false, _ whisper: WhisperReadiness? = nil,
                        mic: String = "granted") -> DictationStartPolicy.Decision {
        DictationStartPolicy.decide(isRecording: recording, whisper: whisper ?? self.whisper(), microphone: mic)
    }

    private func refusal(_ decision: DictationStartPolicy.Decision) -> ControlError? {
        if case .refuse(let error) = decision { return error }
        return nil
    }

    func testStartPolicyMatrix() {
        XCTAssertEqual(decide(), .start)
        XCTAssertEqual(decide(recording: true, whisper(enabled: false, installed: []), mic: "denied"), .alreadyRecording,
                       "already recording is a success, whatever else is true")
        XCTAssertEqual(refusal(decide(whisper(enabled: false)))?.code, .unavailable)
        XCTAssertEqual(refusal(decide(whisper(installed: [])))?.code, .unavailable)
        XCTAssertEqual(refusal(decide(whisper(installed: [])))?.hint,
                       "Download it with: voice-hub models download large-v3")
        XCTAssertEqual(refusal(decide(mic: "denied"))?.code, .needsHuman)
        XCTAssertEqual(refusal(decide(mic: "restricted"))?.code, .needsHuman)
        XCTAssertEqual(refusal(decide(mic: "denied"))?.hint,
                       "System Settings → Privacy & Security → Microphone → turn on Voice Hub")
        XCTAssertEqual(decide(mic: "not_determined"), .askForMicrophone)
        XCTAssertEqual(refusal(decide(whisper(enabled: false), mic: "denied"))?.code, .unavailable,
                       "an engine that is off comes first")
    }

    /// Finding #15: on a fresh install Whisper is off only because no model is
    /// downloaded. The answer must name the download, never `models enable
    /// whisper`, which fails until a model exists.
    func testNoModelSaysDownloadNotTurnOn() throws {
        // Fresh install: the saved switch is on, Whisper is off, nothing on disk.
        let fresh = try XCTUnwrap(refusal(decide(whisper(enabled: false, installed: []), mic: "not_determined")))
        XCTAssertEqual(fresh.code, .unavailable, "exit 9, not 7: no microphone prompt can appear yet")
        XCTAssertEqual(fresh.message, "The Whisper model large-v3 isn't downloaded, so speech to text can't run.")
        XCTAssertEqual(fresh.hint, "Download it with: voice-hub models download large-v3",
                       "Whisper turns on by itself after the download while its saved switch is on")
        XCTAssertFalse(fresh.message.contains("turned off"))

        // The person also switched Whisper off: both steps, in order.
        let switchedOff = try XCTUnwrap(refusal(decide(whisper(enabled: false, switchOn: false, installed: []))))
        XCTAssertEqual(switchedOff.hint, "Download it with: voice-hub models download large-v3; "
                       + "then turn speech to text on with: voice-hub models enable whisper")

        // Installed but switched off: that is the only problem.
        let off = try XCTUnwrap(refusal(decide(whisper(enabled: false, switchOn: false))))
        XCTAssertEqual(off.message, "Speech to text (Whisper) is turned off.")
        XCTAssertEqual(off.hint, "Turn it on with: voice-hub models enable whisper")
    }

    func testMissingSelectionOffersTheInstalledModel() throws {
        let turbo = try XCTUnwrap(refusal(decide(whisper(selected: "large-v3-turbo", installed: ["large-v3"]))))
        XCTAssertEqual(turbo.code, .unavailable)
        XCTAssertEqual(turbo.message, "The selected Whisper model large-v3-turbo isn't downloaded.")
        XCTAssertEqual(turbo.hint, "Download it with: voice-hub models download large-v3-turbo, "
                       + "or pick an installed model with: voice-hub settings set stt.model large-v3")

        // A model added by hand and then deleted can't be downloaded by Voice Hub.
        let small = try XCTUnwrap(refusal(decide(whisper(selected: "tiny", installed: ["large-v3"]))))
        XCTAssertEqual(small.hint, "Pick an installed model with: voice-hub settings set stt.model large-v3")
        let smallAlone = try XCTUnwrap(refusal(decide(whisper(enabled: false, selected: "tiny", installed: []))))
        XCTAssertEqual(smallAlone.hint, "Download large-v3 with: voice-hub models download large-v3, "
                       + "then pick it with: voice-hub settings set stt.model large-v3")

        // Another model is on disk, so Whisper being off is the person's choice.
        let offToo = try XCTUnwrap(refusal(decide(whisper(enabled: false, switchOn: false,
                                                          selected: "large-v3-turbo", installed: ["large-v3"]))))
        XCTAssertTrue(offToo.hint?.hasSuffix("; then turn speech to text on with: voice-hub models enable whisper") == true)
    }

    func testWhisperProblemIsWhatStartChecks() {
        XCTAssertNil(DictationStartPolicy.whisperProblem(whisper()))
        XCTAssertEqual(DictationStartPolicy.whisperProblem(whisper(enabled: false, installed: []))?.hint,
                       "Download it with: voice-hub models download large-v3")
        XCTAssertEqual(DictationStartPolicy.whisperProblem(whisper(enabled: false))?.hint,
                       "Turn it on with: voice-hub models enable whisper")
    }

    /// A retry transcribes with the model the job was recorded with
    /// (`DictationJob.model`), never the current selection: the selection
    /// neither blocks a retry nor lets one through.
    func testRetryChecksTheJobsOwnModel() throws {
        let id = "6f1c2a4e-8e0b-4a55-9d53-0b1e2f3a4b5c"
        func retry(_ model: String, _ whisper: WhisperReadiness) -> ControlError? {
            DictationStartPolicy.retryProblem(jobID: id, jobModel: model,
                                              jobModelInstalled: whisper.installedModels.contains(model),
                                              whisper: whisper)
        }
        // Recorded with turbo, then large-v3 (not downloaded yet) was selected:
        // the retry still works, because turbo is on disk.
        let switched = whisper(selected: "large-v3", installed: ["large-v3-turbo"])
        XCTAssertNotNil(DictationStartPolicy.whisperProblem(switched), "a new dictation can't start")
        XCTAssertNil(retry("large-v3-turbo", switched), "the job's own model is installed")

        // The selection is fine, but the job's model was removed since.
        let removed = try XCTUnwrap(retry("large-v3-turbo", whisper()))
        XCTAssertEqual(removed.code, .unavailable)
        XCTAssertEqual(removed.message,
                       "This job was recorded with the Whisper model large-v3-turbo, which isn't on this Mac now.")
        XCTAssertEqual(removed.hint, "Download it with: voice-hub models download large-v3-turbo; "
                       + "then retry it with: voice-hub jobs retry \(id)")
        XCTAssertFalse(removed.hint?.contains("settings set stt.model") == true,
                       "picking another model doesn't change what a retry uses")

        // A model added by hand and deleted since can't come back.
        let manual = try XCTUnwrap(retry("tiny", whisper()))
        XCTAssertEqual(manual.hint, "Voice Hub can't download it. Discard the job with: voice-hub jobs discard \(id) --yes")

        // Nothing on disk at all (the saved switch is on): the download turns
        // Whisper back on, so the only step is the download.
        XCTAssertEqual(retry("large-v3", whisper(enabled: false, installed: []))?.hint,
                       "Download it with: voice-hub models download large-v3; then retry it with: voice-hub jobs retry \(id)")
        // Switched off by the person while another model is on disk.
        XCTAssertEqual(retry("large-v3", whisper(enabled: false, switchOn: false, installed: ["large-v3-turbo"]))?.hint,
                       "Download it with: voice-hub models download large-v3; "
                       + "then turn speech to text on with: voice-hub models enable whisper; "
                       + "then retry it with: voice-hub jobs retry \(id)")
        // The job's model is there and Whisper is off: that's the only problem.
        let off = try XCTUnwrap(retry("large-v3", whisper(enabled: false, switchOn: false)))
        XCTAssertEqual(off.message, "Speech to text (Whisper) is turned off.")
        XCTAssertEqual(off.hint, "Turn it on with: voice-hub models enable whisper")
        XCTAssertNil(retry("large-v3", whisper()))
    }

    // MARK: - dictation.insert_last target

    func testInsertLastNeverTargetsVoiceHub() {
        let own = "com.example.voicehub"
        let ownPID: pid_t = 4242
        let notes = InsertTargetCandidate(pid: 100, bundleID: "com.apple.Notes", name: "Notes", isTerminated: false)
        let safari = InsertTargetCandidate(pid: 101, bundleID: "com.apple.Safari", name: "Safari", isTerminated: false)
        let hub = InsertTargetCandidate(pid: ownPID, bundleID: own, name: "Voice Hub", isTerminated: false)
        let unbundledHub = InsertTargetCandidate(pid: ownPID, bundleID: nil, name: "VoiceApp", isTerminated: false)
        let gone = InsertTargetCandidate(pid: 102, bundleID: "com.apple.Mail", name: "Mail", isTerminated: true)
        func choose(_ front: InsertTargetCandidate?, _ last: InsertTargetCandidate?, bundle: String? = own) -> String? {
            InsertLastTarget.choose(frontmost: front, lastExternal: last, ownBundleID: bundle, ownPID: ownPID)?.name
        }
        XCTAssertEqual(choose(notes, safari), "Notes", "the app in front wins")
        XCTAssertEqual(choose(hub, safari), "Safari", "Voice Hub in front → the last other app")
        XCTAssertEqual(choose(unbundledHub, safari, bundle: nil), "Safari", "matched by pid when unbundled")
        XCTAssertNil(choose(hub, hub))
        XCTAssertNil(choose(hub, nil))
        XCTAssertNil(choose(nil, nil))
        XCTAssertEqual(choose(gone, notes), "Notes")
        XCTAssertNil(choose(hub, gone))
    }

    // MARK: - Permissions

    func testMicrophoneStatusMapping() {
        XCTAssertEqual(DoctorPermissions.microphone(.authorized), "granted")
        XCTAssertEqual(DoctorPermissions.microphone(.denied), "denied")
        XCTAssertEqual(DoctorPermissions.microphone(.notDetermined), "not_determined")
        XCTAssertEqual(DoctorPermissions.microphone(.restricted), "restricted")
        XCTAssertNil(DoctorPermissions.microphoneAction("granted"))
        XCTAssertEqual(DoctorPermissions.microphoneAction("denied"),
                       "System Settings → Privacy & Security → Microphone → turn on Voice Hub")
        XCTAssertNotNil(DoctorPermissions.microphoneAction("not_determined"))
        XCTAssertNotNil(DoctorPermissions.microphoneAction("restricted"))
    }

    func testAccessibilityAndAutomationMapping() {
        XCTAssertEqual(DoctorPermissions.accessibility(trusted: true), "granted")
        XCTAssertEqual(DoctorPermissions.accessibility(trusted: false), "not_granted")
        XCTAssertNil(DoctorPermissions.accessibilityAction("granted"))
        XCTAssertEqual(DoctorPermissions.accessibilityAction("not_granted"),
                       "System Settings → Privacy & Security → Accessibility → turn on Voice Hub")

        XCTAssertEqual(DoctorPermissions.automation(0), "granted")
        XCTAssertEqual(DoctorPermissions.automation(-1743), "denied")
        XCTAssertEqual(DoctorPermissions.automation(-1744), "not_determined")
        XCTAssertEqual(DoctorPermissions.automation(-600), "unknown", "System Events not running")
        XCTAssertEqual(DoctorPermissions.automation(nil), "unknown", "timed out")
        XCTAssertEqual(DoctorPermissions.automation(-50), "unknown")
        XCTAssertEqual(DoctorPermissions.automationAction("denied"),
                       "System Settings → Privacy & Security → Automation → Voice Hub → turn on System Events")
        XCTAssertNil(DoctorPermissions.automationAction("granted"))
        XCTAssertNil(DoctorPermissions.automationAction("unknown"))
        XCTAssertNotNil(DoctorPermissions.automationNote(-600))
        XCTAssertNotNil(DoctorPermissions.automationNote(nil))
        XCTAssertNil(DoctorPermissions.automationNote(0))
    }

    func testFirewallOutputParsing() {
        XCTAssertEqual(DoctorPermissions.firewallState("Firewall is enabled. (State = 1)\n"), "on")
        XCTAssertEqual(DoctorPermissions.firewallState("Firewall is disabled. (State = 0)\n"), "off")
        XCTAssertEqual(DoctorPermissions.firewallState("Firewall is blocking all non-essential incoming connections. (State = 2)"), "on")
        XCTAssertEqual(DoctorPermissions.firewallState(nil), "unknown")
        XCTAssertEqual(DoctorPermissions.firewallState("socketfilterfw: permission denied"), "unknown")

        XCTAssertEqual(DoctorPermissions.stealthMode("Firewall stealth mode is on\n"), true)
        XCTAssertEqual(DoctorPermissions.stealthMode("Stealth mode enabled"), true)
        XCTAssertEqual(DoctorPermissions.stealthMode("Firewall stealth mode is off\n"), false)
        XCTAssertEqual(DoctorPermissions.stealthMode("Stealth mode disabled"), false)
        XCTAssertNil(DoctorPermissions.stealthMode(nil))
        XCTAssertNil(DoctorPermissions.firewallNote(state: "off", stealth: nil))
        XCTAssertTrue(DoctorPermissions.firewallNote(state: "on", stealth: true)?.contains("Stealth") == true)
    }

    func testPermissionReportShape() throws {
        let report = DoctorPermissions.report(microphone: "granted", accessibility: "not_granted",
                                              automation: -600,
                                              firewallOutput: "Firewall is enabled. (State = 1)",
                                              stealthOutput: "Firewall stealth mode is off")
        XCTAssertEqual(Set(try XCTUnwrap(report.objectValue).keys),
                       ["microphone", "accessibility", "automation", "local_network", "firewall",
                        "gatekeeper", "keychain"])
        XCTAssertEqual(report["microphone"], ["status": "granted", "action": nil])
        XCTAssertEqual(report["accessibility"]?["status"], "not_granted")
        XCTAssertEqual(report["automation"]?["status"], "unknown")
        XCTAssertEqual(report["automation"]?["action"], .null)
        XCTAssertEqual(report["local_network"]?["status"], "unknown")
        XCTAssertNotNil(report["local_network"]?["note"]?.stringValue)
        XCTAssertEqual(report["firewall"]?["status"], "on")
        XCTAssertEqual(report["firewall"]?["stealth"], false)
        XCTAssertEqual(report["gatekeeper"]?["status"], "passed")
        XCTAssertEqual(report["keychain"]?["status"], "not_used")

        let unread = DoctorPermissions.report(microphone: "denied", accessibility: "granted", automation: nil,
                                              firewallOutput: nil, stealthOutput: nil)
        XCTAssertEqual(unread["firewall"]?["status"], "unknown")
        XCTAssertEqual(unread["firewall"]?["stealth"], .null)
    }

    // MARK: - Doctor issues

    private let allGranted: JSONValue = DoctorPermissions.report(
        microphone: "granted", accessibility: "granted", automation: 0,
        firewallOutput: "Firewall is disabled. (State = 0)", stealthOutput: "Firewall stealth mode is off")

    private func models(installed: Bool = true, selected: String = "large-v3",
                        verified: JSONValue = true) -> JSONValue {
        ["models": [
            ["id": "large-v3", "engine": "whisper", "kind": "stt", "title": "Whisper large-v3",
             "installed": .bool(installed), "verified": installed ? verified : .null,
             "selected": .bool(selected == "large-v3")],
            ["id": "large-v3-turbo", "engine": "whisper", "kind": "stt", "title": "Whisper large-v3-turbo",
             "installed": false, "verified": nil, "selected": .bool(selected == "large-v3-turbo")],
            ["id": "kokoro", "engine": "kokoro", "kind": "tts", "title": "Kokoro", "installed": true,
             "verified": true, "selected": true],
        ]]
    }

    private let shortcutOK: JSONValue = ["shortcut": "F16", "registered": true, "whisper_enabled": true]

    private func network(lan: (Bool, Bool, String) = (false, false, "switch_off"),
                         tailscale: (Bool, Bool, String) = (false, false, "switch_off"),
                         apiState: String = "ready") -> JSONValue {
        [
            "api": ["enabled": true, "state": .string(apiState), "address": "127.0.0.1:8788",
                    "error": apiState == "failed" ? "Address already in use" : nil],
            "port": 8788,
            "require_key_local": false,
            "loopback": ["open": true],
            "lan": ["switch": .bool(lan.0), "open": .bool(lan.1), "reason": .string(lan.2), "addresses": []],
            "tailscale": ["switch": .bool(tailscale.0), "open": .bool(tailscale.1), "reason": .string(tailscale.2),
                          "addresses": []],
            "keys": ["active": 0, "total": 0],
        ]
    }

    private func issues(permissions: JSONValue? = nil, models: JSONValue? = nil, network: JSONValue? = nil,
                        dictation: JSONValue? = nil) -> [DoctorIssue] {
        DoctorIssues.compute(permissions: permissions ?? allGranted, models: models ?? self.models(),
                             network: network ?? self.network(), dictation: dictation ?? shortcutOK)
    }

    func testHealthySetupHasNoIssues() {
        XCTAssertEqual(issues(), [])
    }

    func testEmptySectionsProduceNoIssues() {
        // WP-B/WP-C return {} until they are merged; that must not invent issues.
        XCTAssertEqual(DoctorIssues.compute(permissions: allGranted, models: [:], network: [:],
                                            dictation: shortcutOK), [])
        XCTAssertEqual(DoctorIssues.compute(permissions: allGranted, models: ["models": []], network: [:],
                                            dictation: shortcutOK), [])
    }

    func testPermissionIssues() {
        func permissions(mic: String = "granted", ax: Bool = true, automation: OSStatus? = 0) -> JSONValue {
            DoctorPermissions.report(microphone: mic, accessibility: DoctorPermissions.accessibility(trusted: ax),
                                     automation: automation, firewallOutput: nil, stealthOutput: nil)
        }
        let denied = issues(permissions: permissions(mic: "denied"))
        XCTAssertEqual(denied.map(\.id), ["microphone"])
        XCTAssertEqual(denied.first?.severity, .action)
        XCTAssertEqual(denied.first?.action, "System Settings → Privacy & Security → Microphone → turn on Voice Hub")
        // Not asked yet is not a fault: macOS asks at the first dictation.
        XCTAssertEqual(issues(permissions: permissions(mic: "not_determined")).first?.severity, .info)
        XCTAssertEqual(issues(permissions: permissions(mic: "restricted")).first?.severity, .action)

        let ax = issues(permissions: permissions(ax: false))
        XCTAssertEqual(ax.map(\.id), ["accessibility"])
        // Optional convenience: reported with its step, never "needs a person".
        XCTAssertEqual(ax.first?.severity, .info)
        XCTAssertEqual(ax.first?.action, "System Settings → Privacy & Security → Accessibility → turn on Voice Hub")

        XCTAssertEqual(issues(permissions: permissions(automation: -1743)).map(\.severity), [.warning])
        XCTAssertEqual(issues(permissions: permissions(automation: -1744)).map(\.severity), [.info])
        XCTAssertEqual(issues(permissions: permissions(automation: -600)), [], "unknown is not an issue")
        XCTAssertEqual(issues(permissions: permissions(automation: nil)), [])
    }

    func testModelIssues() {
        let none = issues(models: models(installed: false))
        XCTAssertEqual(none.map(\.id), ["stt_model"])
        XCTAssertEqual(none.first?.severity, .warning)
        XCTAssertEqual(none.first?.action, "voice-hub models download large-v3")

        let turbo = issues(models: models(selected: "large-v3-turbo"))
        XCTAssertEqual(turbo.map(\.id), ["stt_model"])
        XCTAssertEqual(turbo.first?.action, "voice-hub models download large-v3-turbo")

        let changed = issues(models: models(verified: false))
        XCTAssertEqual(changed.map(\.id), ["model_large-v3"])
        XCTAssertEqual(changed.first?.action, "voice-hub models repair large-v3")
        XCTAssertEqual(issues(models: models(verified: nil)), [], "never fully checked is not an issue")
    }

    func testDictationShortcutIssues() {
        XCTAssertEqual(issues(dictation: ["shortcut": nil, "registered": false, "whisper_enabled": true]).map(\.id),
                       ["dictation_shortcut"])
        let taken = issues(dictation: ["shortcut": "F16", "registered": false, "whisper_enabled": true])
        XCTAssertEqual(taken.map(\.severity), [.warning])
        XCTAssertTrue(taken.first?.message.contains("F16") == true)
        let off = issues(dictation: ["shortcut": "F16", "registered": false, "whisper_enabled": false])
        XCTAssertEqual(off.map(\.id), ["dictation"], "a shortcut can't register while Whisper is off")
        XCTAssertEqual(off.first?.severity, .info)
    }

    private let whisperOff: JSONValue = ["shortcut": "F16", "registered": false, "whisper_enabled": false]

    /// Finding #15, doctor side: "turned off" and "no model" are different
    /// problems with different fixes.
    func testDoctorTellsNoModelApartFromTurnedOff() {
        // Fresh install: the switch is on (whisper_enabled is the saved switch);
        // only the download is missing. The shortcut is off on purpose until
        // then, so its "not registered" is no conflict to report.
        let freshDictation: JSONValue = ["shortcut": "F16", "registered": false,
                                         "whisper_enabled": true, "whisper_ready": false]
        let fresh = issues(models: models(installed: false), dictation: freshDictation)
        XCTAssertEqual(fresh.map(\.id), ["stt_model"])
        // A cleared shortcut is still worth saying, model or not.
        let noShortcut = issues(models: models(installed: false),
                                dictation: ["shortcut": nil, "registered": false, "whisper_enabled": true, "whisper_ready": false])
        XCTAssertEqual(noShortcut.map(\.id), ["stt_model", "dictation_shortcut"])
        XCTAssertEqual(noShortcut.last?.message, "No dictation shortcut is set.")
        XCTAssertEqual(fresh.first?.severity, .warning)
        XCTAssertEqual(fresh.first?.action, "voice-hub models download large-v3")
        XCTAssertFalse(fresh.contains { $0.action?.contains("models enable whisper") == true })

        // Switched off with no model yet: a download alone leaves it off.
        let offNoModel = issues(models: models(installed: false), dictation: whisperOff)
        XCTAssertEqual(offNoModel.map(\.id), ["stt_model", "dictation"])
        XCTAssertEqual(offNoModel.last?.message, "Speech to text is turned off, and stays off after a model is downloaded.")
        XCTAssertEqual(offNoModel.last?.action, "voice-hub models enable whisper")

        // A model is on disk and the person switched Whisper off.
        let off = issues(dictation: whisperOff)
        XCTAssertEqual(off.map(\.id), ["dictation"])
        XCTAssertEqual(off.first?.message, "Speech to text is turned off.")
        XCTAssertEqual(off.first?.action, "voice-hub models enable whisper")

        // Selected model missing, another installed, Whisper off: both fixes work.
        let both = issues(models: models(selected: "large-v3-turbo"), dictation: whisperOff)
        XCTAssertEqual(both.map(\.id), ["stt_model", "dictation"])
        XCTAssertEqual(both.first?.message, "The selected dictation model large-v3-turbo isn't downloaded. "
                       + "Download it, or pick an installed model with: voice-hub settings set stt.model large-v3")
    }

    /// The microphone prompt only appears when a dictation can start, so the
    /// step names what has to happen first.
    func testMicrophonePromptStepNamesWhatComesFirst() {
        let notAsked = DoctorPermissions.report(microphone: "not_determined", accessibility: "granted", automation: 0,
                                                firewallOutput: nil, stealthOutput: nil)
        let prompt = "start a dictation (voice-hub dictation start, or the dictation shortcut) and click Allow when macOS asks"
        XCTAssertEqual(issues(permissions: notAsked).first?.action,
                       "Start a dictation (voice-hub dictation start, or the dictation shortcut) and click Allow when macOS asks")

        let fresh = issues(permissions: notAsked, models: models(installed: false), dictation: shortcutOK)
        XCTAssertEqual(fresh.map(\.id), ["microphone", "stt_model"])
        XCTAssertEqual(fresh.map(\.severity), [.info, .warning])
        XCTAssertEqual(fresh.first?.action, "First run voice-hub models download large-v3, then " + prompt)
        XCTAssertEqual(issues(permissions: notAsked, models: models(installed: false), dictation: whisperOff).first?.action,
                       "First run voice-hub models download large-v3 and voice-hub models enable whisper, then " + prompt)

        XCTAssertEqual(issues(permissions: notAsked, dictation: whisperOff).first?.action,
                       "First run voice-hub models enable whisper, then " + prompt)
        XCTAssertEqual(issues(permissions: notAsked, models: models(selected: "large-v3-turbo"),
                              dictation: whisperOff).first?.action,
                       "First run voice-hub models download large-v3-turbo and voice-hub models enable whisper, then "
                       + prompt)
    }

    func testNoModelDownloadsWhatIsSelected() {
        func stt(_ id: String, title: String, installed: Bool = false, selected: Bool = false, bytes: Int) -> JSONValue {
            ["id": .string(id), "engine": "whisper", "kind": "stt", "title": .string(title),
             "installed": .bool(installed), "verified": nil, "selected": .bool(selected), "bytes": .int(bytes)]
        }
        let v3 = { (installed: Bool, selected: Bool) in
            stt("large-v3", title: "Whisper large-v3", installed: installed, selected: selected, bytes: 3_095_033_483)
        }
        let turbo = { (selected: Bool) in
            stt("large-v3-turbo", title: "Whisper large-v3-turbo", selected: selected, bytes: 1_624_555_275)
        }

        let fresh = issues(models: ["models": [v3(false, true), turbo(false)], "selected_stt": "large-v3"])
        XCTAssertEqual(fresh.first?.message,
                       "No dictation model is downloaded, so dictation can't start. Whisper large-v3 is a one-time 3.1 GB download.")

        // large-v3-turbo stays selected after it was removed: download that one.
        let turboSelected = issues(models: ["models": [v3(false, false), turbo(true)], "selected_stt": "large-v3-turbo"])
        XCTAssertEqual(turboSelected.first?.action, "voice-hub models download large-v3-turbo")
        XCTAssertEqual(turboSelected.first?.message,
                       "No dictation model is downloaded, so dictation can't start. Whisper large-v3-turbo is a one-time 1.6 GB download.")

        // A model added by hand is listed only while on disk; selected_stt still names it.
        let goneAlone = issues(models: ["models": [v3(false, false), turbo(false)], "selected_stt": "small"])
        XCTAssertEqual(goneAlone.first?.action, "voice-hub models download large-v3")
        XCTAssertTrue(goneAlone.first?.message.hasSuffix(
            "The selected model small isn't one Voice Hub downloads, so pick large-v3 afterwards.") == true)
        let gone = issues(models: ["models": [v3(true, false), turbo(false)], "selected_stt": "small"])
        XCTAssertEqual(gone.map(\.id), ["stt_model"])
        XCTAssertEqual(gone.first?.message, "The selected dictation model small is no longer on this Mac.")
        XCTAssertEqual(gone.first?.action, "voice-hub settings set stt.model large-v3")
    }

    func testDamagedFileInsideTheAppIsNotSentToRepair() {
        let models: JSONValue = ["models": [
            ["id": "large-v3", "kind": "stt", "title": "Whisper large-v3", "installed": true, "verified": true,
             "selected": true, "downloadable": true],
            ["id": "kokoro", "kind": "tts", "title": "Kokoro", "installed": true, "verified": false,
             "selected": true, "downloadable": false],
        ]]
        let found = issues(models: models)
        XCTAssertEqual(found.map(\.id), ["model_kokoro"])
        XCTAssertEqual(found.first?.action, "It ships inside the app: install Voice Hub again to replace it.",
                       "voice-hub models repair refuses a file that ships inside the app")
    }

    func testTakenShortcutGetsADifferentSuggestion() {
        XCTAssertEqual(DoctorIssues.replacementShortcut(for: "F16"), "cmd+shift+d")
        XCTAssertEqual(DoctorIssues.replacementShortcut(for: "⇧⌘D"), "ctrl+shift+d", "never suggest the one that failed")
        XCTAssertEqual(DoctorIssues.replacementShortcut(for: "?!"), "cmd+shift+d")
        XCTAssertEqual(issues(dictation: ["shortcut": "⇧⌘D", "registered": false, "whisper_enabled": true]).first?.action,
                       "voice-hub settings set shortcuts.dictation.1 ctrl+shift+d")
    }

    /// Every doctor report this rule set can produce, from the inputs below.
    private func everyIssueSet() -> [(mic: String, issues: [DoctorIssue])] {
        let modelSets: [JSONValue] = [models(), models(installed: false), models(selected: "large-v3-turbo"),
                                      models(verified: false)]
        let dictationSets: [JSONValue] = [
            shortcutOK, whisperOff, ["shortcut": "F16", "registered": false, "whisper_enabled": true],
            ["shortcut": "⇧⌘D", "registered": false, "whisper_enabled": true],
            ["shortcut": nil, "registered": false, "whisper_enabled": true],
        ]
        let networkSets: [JSONValue] = [network(), network(apiState: "failed"),
                                        network(lan: (true, false, "no_keys"), tailscale: (true, false, "api_off")),
                                        network(lan: (true, true, "open"), tailscale: (true, false, "failed"))]
        var result: [(String, [DoctorIssue])] = []
        for mic in ["granted", "denied", "not_determined", "restricted"] {
            for trusted in [true, false] {
                for automation: OSStatus? in [0, -1743, -1744, -600, nil] {
                    let permissions = DoctorPermissions.report(
                        microphone: mic, accessibility: DoctorPermissions.accessibility(trusted: trusted),
                        automation: automation, firewallOutput: "Firewall is enabled. (State = 1)",
                        stealthOutput: "Firewall stealth mode is on")
                    for models in modelSets {
                        for dictation in dictationSets {
                            for network in networkSets {
                                result.append((mic, issues(permissions: permissions, models: models,
                                                           network: network, dictation: dictation)))
                            }
                        }
                    }
                }
            }
        }
        return result
    }

    /// Decision D2: `action` (the CLI exits 7) only for a microphone that is
    /// denied or restricted. Microphone not asked yet and Accessibility are
    /// info, Automation denied is a warning, and nothing else needs a person.
    func testOnlyABlockedMicrophoneNeedsAPerson() {
        for (mic, found) in everyIssueSet() {
            let blocked = mic == "denied" || mic == "restricted"
            XCTAssertEqual(found.filter { $0.severity == .action }.map(\.id), blocked ? ["microphone"] : [],
                           "microphone \(mic): \(found.map(\.id))")
        }
        func permissions(mic: String = "granted", ax: Bool = true, automation: OSStatus? = 0) -> JSONValue {
            DoctorPermissions.report(microphone: mic, accessibility: DoctorPermissions.accessibility(trusted: ax),
                                     automation: automation, firewallOutput: nil, stealthOutput: nil)
        }
        func severity(_ id: String, _ permissions: JSONValue) -> DoctorIssue.Severity? {
            issues(permissions: permissions).first { $0.id == id }?.severity
        }
        XCTAssertEqual(severity("microphone", permissions(mic: "denied")), .action)
        XCTAssertEqual(severity("microphone", permissions(mic: "restricted")), .action)
        XCTAssertEqual(severity("microphone", permissions(mic: "not_determined")), .info)
        XCTAssertEqual(severity("accessibility", permissions(ax: false)), .info)
        XCTAssertEqual(severity("automation", permissions(automation: -1743)), .warning)
        XCTAssertEqual(severity("automation", permissions(automation: -1744)), .info)
    }

    /// Every step is a voice-hub command that exists and takes these
    /// arguments, or a System Settings path, or plain advice for a person.
    func testEveryStepIsARealCommandOrSettingsPath() throws {
        var steps = Set<String>()
        for (_, found) in everyIssueSet() { steps.formUnion(found.compactMap(\.action)) }
        for status in ["denied", "not_determined", "restricted"] {
            steps.insert(try XCTUnwrap(DoctorPermissions.microphoneAction(status)))
        }
        steps.insert(try XCTUnwrap(DoctorPermissions.automationAction("denied")))
        steps.insert(try XCTUnwrap(DoctorPermissions.automationAction("not_determined")))
        XCTAssertGreaterThan(steps.count, 15, "the sample reports should reach most rules")

        let personSteps = ["Ask whoever manages this Mac", "install Voice Hub again", "Click OK when macOS asks"]
        for step in steps {
            let words = step.split(separator: " ").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "(),;")) }
            // `--yes` is the consent flag for secret/control commands (#101); the command follows it.
            let commands = words.indices.filter { words[$0] == "voice-hub" }
                .map { Array(words[($0 + 1)...].drop { $0 == "--yes" }) }
            if commands.isEmpty, !step.contains("System Settings → ") {
                XCTAssertTrue(personSteps.contains { step.contains($0) }, "not a command or a settings path: \(step)")
            }
            for command in commands {
                func argument(_ index: Int) -> String { index < command.count ? command[index] : "" }
                let placeholder = argument(2).hasPrefix("<")
                switch (argument(0), argument(1)) {
                case ("models", "download"), ("models", "repair"):
                    XCTAssertFalse(ManagedModel.model(argument(2))?.assets.isEmpty ?? true, step)
                case ("models", "enable"):
                    XCTAssertTrue(["whisper", "kokoro", "piper"].contains(argument(2)), step)
                case ("settings", "set"):
                    XCTAssertNotNil(SettingsRegistry.definition(argument(2)), step)
                    if argument(2).hasPrefix("shortcuts.") {
                        XCTAssertNoThrow(try ShortcutParser.parse(argument(3)), step)
                    } else {
                        XCTAssertEqual(argument(2), "stt.model", step)
                        XCTAssertTrue(STTModelSelection.selectable(installed: []).contains(argument(3)), step)
                    }
                case ("network", "api"):
                    XCTAssertEqual(argument(2), "on", step)
                case ("network", "port"), ("keys", "create"):
                    XCTAssertTrue(placeholder, step)
                case ("pair", _):
                    XCTAssertTrue(argument(1).hasPrefix("<"), step)
                case ("dictation", "start"):
                    break
                default:
                    XCTFail("unknown command in step: \(step)")
                }
            }
            for path in step.components(separatedBy: "System Settings → ").dropFirst() {
                XCTAssertTrue(path.hasPrefix("Privacy & Security → ") || path.hasPrefix("Network → Firewall → Options"),
                              step)
            }
        }
    }

    func testNetworkIssues() {
        let noKeys = issues(network: network(lan: (true, false, "no_keys")))
        XCTAssertEqual(noKeys.map(\.id), ["lan_closed"])
        XCTAssertEqual(noKeys.first?.severity, .warning)
        XCTAssertEqual(noKeys.first?.message, "Local network access is on but closed: no device is paired yet.")

        XCTAssertEqual(issues(network: network(tailscale: (true, false, "api_off"))).map(\.id), ["tailscale_closed"])
        XCTAssertEqual(issues(network: network(apiState: "failed")).map(\.id), ["api"])
        XCTAssertTrue(issues(network: network(apiState: "failed")).first?.message
            .contains("Address already in use") == true)

        // An open remote listener with the firewall on gets the two notes.
        let firewallOn = DoctorPermissions.report(microphone: "granted", accessibility: "granted", automation: 0,
                                                  firewallOutput: "Firewall is enabled. (State = 1)",
                                                  stealthOutput: "Firewall stealth mode is on")
        let open = issues(permissions: firewallOn, network: network(lan: (true, true, "open")))
        XCTAssertEqual(open.map(\.id), ["firewall", "local_network"])
        XCTAssertEqual(Set(open.map(\.severity)), [.info])
        XCTAssertEqual(issues(permissions: firewallOn, network: network(tailscale: (true, true, "open"))).map(\.id),
                       ["firewall"])
        XCTAssertEqual(issues(permissions: firewallOn), [], "loopback only: the firewall doesn't matter")
    }

    func testIssueJSONShape() {
        let issue = DoctorIssue(id: "microphone", severity: .action, message: "m", action: nil)
        XCTAssertEqual(issue.json, ["id": "microphone", "severity": "action", "message": "m", "action": nil])
    }

    // MARK: - Command table and early refusals

    func testEveryWPD2CommandIsRegistered() {
        XCTAssertEqual(Set(DictationControlCommands.handlers.keys), [
            "history.list", "history.show", "history.copy", "history.copy_last", "history.clear",
            "jobs.list", "jobs.retry", "jobs.discard", "jobs.insert",
            "dictation.start", "dictation.stop", "dictation.toggle", "dictation.cancel", "dictation.insert_last",
            "tts.speak", "tts.speak_selection", "tts.stop", "tts.pause", "doctor",
        ])
    }

    /// Runs a handler with no app state; only refusals that happen before the
    /// handler touches the app can answer.
    private func run(_ cmd: String, _ args: JSONValue = [:]) -> ControlResult? {
        let recorder = ControlReplyRecorder()
        let request = ControlRequest(cmd: cmd, args: args)
        guard let handler = DictationControlCommands.handlers[cmd] else {
            XCTFail("\(cmd) is not registered")
            return nil
        }
        handler(ControlCall(request: request, body: Data(), reply: recorder.replier(requestID: request.id),
                            appState: nil))
        XCTAssertTrue(recorder.wait(timeout: 1), "\(cmd) should refuse without waiting for the app")
        return recorder.result
    }

    func testDestructiveCommandsNeedConfirmation() {
        for cmd in ["history.clear", "jobs.discard", "dictation.cancel"] {
            XCTAssertEqual(run(cmd, ["id": "3f9a1c2e"])?.error?.code, .confirmationRequired, cmd)
            XCTAssertEqual(run(cmd, ["id": "3f9a1c2e", "confirm": false])?.error?.code, .confirmationRequired, cmd)
        }
    }

    func testArgumentChecksAnswerBeforeTouchingTheApp() {
        XCTAssertEqual(run("tts.speak")?.error?.code, .invalidArgument)
        XCTAssertEqual(run("tts.speak", ["text": ""])?.error?.code, .invalidArgument)
        XCTAssertEqual(run("history.list", ["limit": 0])?.error?.code, .invalidArgument)
        XCTAssertEqual(run("history.list", ["limit": "lots"])?.error?.code, .invalidArgument)
    }
}
