import XCTest
@testable import VoiceCore

/// Pure-logic coverage for the decoupled capture→transcribe queue. The
/// state derivation is the part most likely to regress silently: if `sttState`
/// stops reflecting the mic + queue, the menu-bar icon and the "record again
/// while transcribing" behavior both break with no compile error.
final class DictationQueueTests: XCTestCase {

    private func job(_ state: DictationJobState) -> DictationJob {
        DictationJob(
            id: UUID(), state: state,
            audioPath: "/tmp/x.wav", nativePath: nil,
            model: .largeV3, language: "en",
            targetPID: nil, targetName: "TextEdit", targetBundleID: "com.apple.TextEdit",
            insertionMode: "paste", createdAt: Date(),
            transcript: nil, error: nil, canceller: TranscriptionCanceller())
    }

    // MARK: - STTState.summarize

    func testRecordingWinsOverEverything() {
        // Even with jobs draining, an active mic means the icon shows recording.
        let jobs = [job(.transcribing), job(.queued)]
        XCTAssertEqual(STTState.summarize(isRecording: true, jobs: jobs), .recording)
    }

    func testTranscribingWhenAnyJobActiveAndMicFree() {
        XCTAssertEqual(STTState.summarize(isRecording: false, jobs: [job(.queued)]), .transcribing)
        XCTAssertEqual(STTState.summarize(isRecording: false, jobs: [job(.transcribing)]), .transcribing)
    }

    func testIdleWhenMicFreeAndNoActiveJobs() {
        XCTAssertEqual(STTState.summarize(isRecording: false, jobs: []), .idle)
        // Terminal jobs left in the list (e.g. a lingering failed row) don't
        // count as "in flight".
        let terminal = [job(.delivered), job(.failed), job(.cancelled)]
        XCTAssertEqual(STTState.summarize(isRecording: false, jobs: terminal), .idle)
    }

    // MARK: - Lifecycle flags

    func testActiveAndTerminalPartitionEveryState() {
        for s in [DictationJobState.queued, .transcribing] {
            XCTAssertTrue(s.isActive, "\(s) should be active")
            XCTAssertFalse(s.isTerminal, "\(s) should not be terminal")
        }
        for s in [DictationJobState.delivered, .failed, .cancelled] {
            XCTAssertTrue(s.isTerminal, "\(s) should be terminal")
            XCTAssertFalse(s.isActive, "\(s) should not be active")
        }
        // `.ready` is the brief in-between (transcript produced, delivering) —
        // neither queued/transcribing nor a resting terminal state.
        XCTAssertFalse(DictationJobState.ready.isActive)
        XCTAssertFalse(DictationJobState.ready.isTerminal)
    }

    func testRawValuesAreStable() {
        // These strings surface in diagnostics; keep them stable.
        XCTAssertEqual(DictationJobState.queued.rawValue, "queued")
        XCTAssertEqual(DictationJobState.transcribing.rawValue, "transcribing")
        XCTAssertEqual(DictationJobState.delivered.rawValue, "delivered")
    }

    // MARK: - Persistence / restart recovery

    func testSnapshotRoundTripsDurableFields() {
        let j = job(.transcribing)
        let restored = j.snapshot
        XCTAssertEqual(restored.id, j.id)
        XCTAssertEqual(restored.audioPath, j.audioPath)
        XCTAssertEqual(restored.model, j.model.rawValue)
        XCTAssertEqual(restored.language, j.language)
        XCTAssertEqual(restored.targetBundleID, j.targetBundleID)
        XCTAssertEqual(restored.insertionMode, j.insertionMode)
    }

    func testSnapshotIsCodable() throws {
        let snap = job(.queued).snapshot
        let data = try JSONEncoder().encode([snap])
        let back = try JSONDecoder().decode([DictationJobSnapshot].self, from: data)
        XCTAssertEqual(back.count, 1)
        XCTAssertEqual(back[0].id, snap.id)
        XCTAssertEqual(back[0].audioPath, snap.audioPath)
    }

    func testRecoveredStateDependsOnTranscript() {
        var j = job(.ready)
        j.transcript = "hello world"
        XCTAssertEqual(j.snapshot.recoveredState, .ready,
                       "a transcribed job should recover as ready (manual insert)")
        let untranscribed = job(.transcribing) // transcript nil
        XCTAssertEqual(untranscribed.snapshot.recoveredState, .queued,
                       "an untranscribed job should recover as queued (re-transcribe)")
    }

    // MARK: - Speech servers (#53): where the transcript was made survives a relaunch

    func testSnapshotKeepsTheOriginOfATranscribedJob() throws {
        var made = job(.ready)
        made.transcript = "from the server"
        made.origin = .server
        made.originServer = "Studio Linux"
        let data = try JSONEncoder().encode([made.snapshot])
        let back = try JSONDecoder().decode([DictationJobSnapshot].self, from: data)
        XCTAssertEqual(back.first?.origin, .server)
        XCTAssertEqual(back.first?.originServer, "Studio Linux", "which server, too (issue #80)")
        XCTAssertEqual(back.first?.transcript, "from the server")
        XCTAssertEqual(back.first?.recoveredState, .ready)
    }

    func testAnUntranscribedJobHasNoOrigin() {
        var queued = job(.queued)
        queued.origin = .server   // e.g. a stale value: there is no transcript to describe
        queued.originServer = "Studio Linux"
        XCTAssertNil(queued.snapshot.origin)
        XCTAssertNil(queued.snapshot.originServer)
        XCTAssertNil(job(.failed).snapshot.origin)
    }

    func testAManifestFromBeforeTheServerHasNoOrigin() throws {
        // The shape older versions wrote: no `origin` key. Recovery then
        // records the kept transcript as `.unknown`.
        let id = UUID()
        let old = Data(("[{\"id\":\"\(id.uuidString)\",\"audioPath\":\"/rec/a.wav\",\"model\":\"large-v3\","
            + "\"language\":\"en\",\"targetName\":\"\",\"insertionMode\":\"none\",\"createdAt\":700000000,"
            + "\"transcript\":\"an old transcript\"}]").utf8)
        let back = try JSONDecoder().decode([DictationJobSnapshot].self, from: old)
        XCTAssertEqual(back.first?.id, id)
        XCTAssertNil(back.first?.origin)
        XCTAssertEqual(back.first?.transcript, "an old transcript")
    }

    func testRetryForgetsTheOriginOfTheFailedAttempt() throws {
        var failed = job(.failed)
        failed.origin = .server
        let retried = try XCTUnwrap(DictationLifecycle.retrying(failed, fileExists: { _ in true }))
        XCTAssertNil(retried.origin, "the retry's own result sets it")
        XCTAssertNil(retried.transcript)
    }

    // MARK: - Restart-recovery cleanup / retention

    private func snap(_ audioPath: String, transcript: String? = nil) -> DictationJobSnapshot {
        DictationJobSnapshot(
            id: UUID(), audioPath: audioPath, model: "large-v3", language: "en",
            targetName: "TextEdit", targetBundleID: "com.apple.TextEdit",
            insertionMode: "paste", createdAt: Date(), transcript: transcript)
    }

    func testSweepDeletesOrphanFilesWithNoSnapshot() {
        let kept = "/rec/keep.wav", orphan = "/rec/orphan.wav"
        let plan = DictationRecovery.sweepPlan(snapshots: [snap(kept)],
                                               filesOnDisk: [kept, orphan])
        XCTAssertEqual(plan.keptAudio, [kept])
        XCTAssertEqual(plan.sweep, [orphan], "a file no snapshot references must be swept")
    }

    func testSweepNeverDeletesAReferencedRecording() {
        let a = "/rec/a.wav", b = "/rec/b.wav"
        let plan = DictationRecovery.sweepPlan(snapshots: [snap(a), snap(b, transcript: "hi")],
                                               filesOnDisk: [a, b])
        XCTAssertTrue(plan.sweep.isEmpty, "referenced recordings must survive — no lost audio")
        XCTAssertEqual(plan.keptAudio, [a, b])
    }

    func testManifestEntryWithMissingAudioIsNotKept() {
        // A manifest entry whose file vanished is unrecoverable; it must not mark
        // a non-existent path as kept, and must not fabricate a sweep target.
        let present = "/rec/here.wav", gone = "/rec/gone.wav"
        let plan = DictationRecovery.sweepPlan(snapshots: [snap(present), snap(gone)],
                                               filesOnDisk: [present])
        XCTAssertEqual(plan.keptAudio, [present])
        XCTAssertTrue(plan.sweep.isEmpty)
    }

    func testEmptyManifestSweepsEveryOrphan() {
        let files = ["/rec/1.wav", "/rec/2.wav"]
        let plan = DictationRecovery.sweepPlan(snapshots: [], filesOnDisk: files)
        XCTAssertEqual(Set(plan.sweep), Set(files), "no manifest → every file is an orphan")
        XCTAssertTrue(plan.keptAudio.isEmpty)
    }

    func testDisplayTargetFallsBackWhenBlank() {
        var j = job(.queued)
        XCTAssertEqual(j.displayTarget, "TextEdit")
        j = DictationJob(
            id: j.id, state: .queued, audioPath: j.audioPath, nativePath: nil,
            model: j.model, language: j.language, targetPID: nil, targetName: "",
            targetBundleID: nil, insertionMode: "paste", createdAt: j.createdAt,
            transcript: nil, error: nil, canceller: TranscriptionCanceller())
        XCTAssertEqual(j.displayTarget, "—")
    }

    // MARK: - Retryable failure lifecycle

    private func temporaryJob(state: DictationJobState = .transcribing) throws -> (DictationJob, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicehub-dictation-lifecycle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let audio = directory.appendingPathComponent("source.wav")
        try Data("audio".utf8).write(to: audio)
        let created = DictationJob(
            id: UUID(), state: state, audioPath: audio.path, nativePath: nil,
            model: .largeV3, language: "en", targetPID: nil,
            targetName: "TextEdit", targetBundleID: "com.apple.TextEdit",
            insertionMode: "paste", createdAt: Date(), transcript: nil,
            error: nil, canceller: TranscriptionCanceller())
        return (created, directory)
    }

    func testTranscriptionFailureMarksJobFailedWithoutDeletingSource() throws {
        let (original, directory) = try temporaryJob()
        defer { try? FileManager.default.removeItem(at: directory) }

        let failed = DictationLifecycle.failed(original, error: "No transcription returned.")

        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.error, "No transcription returned.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: failed.audioPath))
    }

    func testRetryRequeuesRetainedSourceForProcessing() throws {
        let (original, directory) = try temporaryJob(state: .failed)
        defer { try? FileManager.default.removeItem(at: directory) }

        let retried = try XCTUnwrap(DictationLifecycle.retrying(
            original,
            fileExists: FileManager.default.fileExists(atPath:)
        ))

        XCTAssertEqual(retried.id, original.id)
        XCTAssertEqual(retried.state, .queued)
        XCTAssertEqual(retried.audioPath, original.audioPath)
        XCTAssertNil(retried.error)
        XCTAssertTrue(FileManager.default.fileExists(atPath: retried.audioPath))
    }

    func testRetryUsesNormalizedAudioWhenNativeSourceWasAlreadyConsumed() throws {
        let (original, directory) = try temporaryJob(state: .failed)
        defer { try? FileManager.default.removeItem(at: directory) }
        let missingNative = directory.appendingPathComponent("source.native.wav").path
        let failed = DictationJob(
            id: original.id, state: .failed, audioPath: original.audioPath,
            nativePath: missingNative, model: original.model, language: original.language,
            targetPID: original.targetPID, targetName: original.targetName,
            targetBundleID: original.targetBundleID, insertionMode: original.insertionMode,
            createdAt: original.createdAt, transcript: nil, error: "decoder failed",
            canceller: TranscriptionCanceller())

        XCTAssertTrue(DictationLifecycle.hasRetryableSource(
            failed,
            fileExists: FileManager.default.fileExists(atPath:)
        ))
        XCTAssertFalse(DictationLifecycle.requiresNormalization(
            failed,
            fileExists: FileManager.default.fileExists(atPath:)
        ))
    }

    func testMissingSourceDisablesRetry() throws {
        let (original, directory) = try temporaryJob(state: .failed)
        try FileManager.default.removeItem(at: directory)

        XCTAssertFalse(DictationLifecycle.hasRetryableSource(
            original,
            fileExists: FileManager.default.fileExists(atPath:)
        ))
        XCTAssertNil(DictationLifecycle.retrying(
            original,
            fileExists: FileManager.default.fileExists(atPath:)
        ))
    }

    func testSuccessfulCompletionDeletesSource() throws {
        let (completed, directory) = try temporaryJob(state: .delivered)
        defer { try? FileManager.default.removeItem(at: directory) }

        DictationLifecycle.cleanupSource(for: completed, reason: .success)

        XCTAssertFalse(FileManager.default.fileExists(atPath: completed.audioPath))
    }

    func testExplicitDiscardDeletesSource() throws {
        let (failed, directory) = try temporaryJob(state: .failed)
        defer { try? FileManager.default.removeItem(at: directory) }

        DictationLifecycle.cleanupSource(for: failed, reason: .discard)

        XCTAssertFalse(FileManager.default.fileExists(atPath: failed.audioPath))
    }

    func testRetryableFailedJobRemainsInRecoveryManifest() throws {
        let (failed, directory) = try temporaryJob(state: .failed)
        defer { try? FileManager.default.removeItem(at: directory) }

        let snapshots = DictationRecovery.snapshotsToPersist(
            jobs: [failed],
            fileExists: FileManager.default.fileExists(atPath:)
        )

        XCTAssertEqual(snapshots.map(\.id), [failed.id])
        XCTAssertEqual(snapshots.first?.recoveredState, .queued)
        let plan = DictationRecovery.sweepPlan(
            snapshots: snapshots,
            filesOnDisk: [failed.audioPath]
        )
        XCTAssertEqual(plan.keptAudio, [failed.audioPath])
        XCTAssertTrue(plan.sweep.isEmpty)
    }

    /// Only a failed history-only job that has its transcript retries by
    /// saving to Recent again; anything else transcribes again.
    func testRetrySavesHistoryOnlyForAFailedHistoryOnlyJobWithItsTranscript() {
        func make(_ state: DictationJobState, insertion: String, transcript: String?) -> DictationJob {
            DictationJob(id: UUID(), state: state, audioPath: "/tmp/a.wav", nativePath: nil,
                         model: .largeV3, language: "en", targetPID: nil, targetName: "", targetBundleID: nil,
                         insertionMode: insertion, createdAt: Date(), transcript: transcript, error: nil,
                         canceller: TranscriptionCanceller())
        }
        XCTAssertTrue(DictationLifecycle.retrySavesHistory(make(.failed, insertion: DictationInsertionMode.none, transcript: "text")))
        XCTAssertFalse(DictationLifecycle.retrySavesHistory(make(.failed, insertion: DictationInsertionMode.none, transcript: nil)))
        XCTAssertFalse(DictationLifecycle.retrySavesHistory(make(.failed, insertion: DictationInsertionMode.paste, transcript: "text")))
        XCTAssertFalse(DictationLifecycle.retrySavesHistory(make(.queued, insertion: DictationInsertionMode.none, transcript: "text")))
    }
}
