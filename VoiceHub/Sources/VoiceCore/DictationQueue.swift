import Foundation
import ApplicationServices

/// One captured recording moving through the STT pipeline. Carries everything
/// needed to transcribe it and to deliver the result back to the app that was
/// frontmost when recording STARTED — never to whatever is focused later.
struct DictationJob: Identifiable {
    let id: UUID
    var state: DictationJobState

    /// Durable 16 kHz mono WAV to transcribe. For a selected-device capture this
    /// is produced by normalizing `nativePath` at the front of the worker.
    let audioPath: String
    /// Set only for selected-device (non-default-mic) captures, which arrive at
    /// the device's native rate and must be resampled before whisper.
    let nativePath: String?

    let model: STTModel
    let language: String

    // Original-target descriptor, snapshotted at recording start.
    let targetPID: pid_t?
    let targetName: String
    let targetBundleID: String?
    /// How the transcript should reach the target: `DictationInsertionMode.paste`
    /// (guarded delivery, the shortcut's behaviour) or `.none` (history only,
    /// `voice-hub dictation stop` without `--insert`). After successful delivery
    /// with failed history persistence, becomes `.none`: Retry saves only and
    /// a restart must not offer to insert the already-delivered text twice.
    var insertionMode: String

    let createdAt: Date
    var transcript: String?
    var error: String?
    /// True when delivery couldn't prove the original target, so the transcript
    /// is held (clipboard untouched) awaiting an explicit user "Insert" rather
    /// than being pasted into a possibly-wrong app.
    var needsManualInsert: Bool = false
    /// A capture failure requires explicit retry, including after relaunch.
    var captureFailure: String? = nil

    /// Per-job cancellation — cancelling one queued/in-flight job never touches
    /// the others (contrast the old single global `sttGeneration`).
    let canceller: TranscriptionCanceller

    /// The specific window (Accessibility element) that was focused in the target
    /// app when recording STARTED, so delivery raises THAT window rather than
    /// whatever window of the same app is frontmost at delivery time (for example, two
    /// Terminal windows share one PID → both transcripts landed in the first).
    /// Transient like `canceller`: an AX element ref can't be persisted, so a
    /// restart-recovered job has nil here and falls back to app-level delivery.
    /// Note: separate WINDOWS can be targeted; tmux panes inside ONE window
    /// cannot — macOS Accessibility can't see individual panes.
    var targetWindow: AXUIElement? = nil

    /// What that window was SHOWING when recording started (its `AXDocument` URL,
    /// and title for diagnostics). The window reference alone can't catch a
    /// navigation — a browser window keeps the same AX element while the page
    /// under it changes — so this is what stops a transcript landing in a
    /// different page/tab than the one it was dictated into. Transient for the
    /// same reason as `targetWindow`.
    var capturedFingerprint: TargetFingerprint = .empty

    /// Where `transcript` was made (a speech server or this Mac); nil until
    /// transcribed. Saved in the manifest so a relaunch keeps it.
    var origin: TranscriptOrigin? = nil
    /// With `.server`: that server's name in the list at the time.
    var originServer: String? = nil

    /// A short human label for the popover queue list. A history-only job
    /// (started and stopped from the voice-hub command) goes to Recent only.
    var displayTarget: String {
        if insertionMode == DictationInsertionMode.none { return L("Recent only") }
        return targetName.isEmpty ? "—" : targetName
    }
}

/// The on-disk form of a job, so the queue survives an app restart/crash
/// without losing recorded audio ("jobs survive app restart"). Only the
/// durable facts are stored; the live `canceller` and the (restart-invalid) PID
/// are recreated/dropped on recovery.
struct DictationJobSnapshot: Codable {
    let id: UUID
    let audioPath: String
    let nativePath: String?
    let model: String
    let language: String
    let targetName: String
    let targetBundleID: String?
    let insertionMode: String
    let createdAt: Date
    /// Present when the job had already been transcribed before the restart —
    /// such a job is recovered as "ready to insert" (the original target/focus
    /// can't be trusted across a restart), never re-transcribed.
    let transcript: String?

    /// Optional for compatibility with manifests written before capture checks.
    let captureFailure: String?

    /// Where `transcript` was made. Absent in manifests written before
    /// Voice Hub recorded it: such a transcript is recovered as `.unknown`.
    let origin: TranscriptOrigin?
    /// The server's name with `.server`; absent before the server list.
    let originServer: String?

    init(
        id: UUID, audioPath: String, nativePath: String? = nil,
        model: String, language: String, targetName: String,
        targetBundleID: String?, insertionMode: String, createdAt: Date,
        transcript: String?, captureFailure: String? = nil, origin: TranscriptOrigin? = nil,
        originServer: String? = nil
    ) {
        self.id = id
        self.audioPath = audioPath
        self.nativePath = nativePath
        self.model = model
        self.language = language
        self.targetName = targetName
        self.targetBundleID = targetBundleID
        self.insertionMode = insertionMode
        self.createdAt = createdAt
        self.transcript = transcript
        self.captureFailure = captureFailure
        self.origin = origin
        self.originServer = origin == .server ? originServer : nil
    }
}

extension DictationJobSnapshot {
    /// The state a recovered job takes before any delivery is attempted: a job
    /// that was already transcribed comes back ready (for a manual insert), one
    /// that wasn't goes back into the queue to be transcribed again.
    var recoveredState: DictationJobState {
        captureFailure != nil ? .failed : (transcript == nil ? .queued : .ready)
    }
}

extension DictationJob {
    var snapshot: DictationJobSnapshot {
        DictationJobSnapshot(
            id: id, audioPath: audioPath, nativePath: nativePath,
            model: model.rawValue, language: language,
            targetName: targetName, targetBundleID: targetBundleID,
            insertionMode: insertionMode, createdAt: createdAt,
            transcript: transcript, captureFailure: captureFailure,
            origin: transcript == nil ? nil : origin,
            originServer: transcript == nil ? nil : originServer)
    }
}

/// How long one job's transcription took, measured on the worker from the
/// moment it started that job, and how long its audio is. Logged on the job's
/// own line so per-job timing never depends on pairing neighbouring lines.
struct DictationTiming: Equatable {
    let seconds: TimeInterval
    let audioSeconds: TimeInterval?

    /// " in 12.3s (audio 45.6s)", appended to "transcribed N chars".
    var logText: String {
        var text = String(format: " in %.1fs", seconds)
        if let audioSeconds { text += String(format: " (audio %.1fs)", audioSeconds) }
        return text
    }
}

enum DictationTerminalReason {
    case success
    case discard
}

/// Values of `DictationJob.insertionMode` (persisted in the manifest).
enum DictationInsertionMode {
    /// Deliver into the app decided at stop, through the guarded ladder.
    static let paste = "paste"
    /// Keep the transcript in Recent (and the last transcript) only; never type
    /// it into another app.
    static let none = "none"
}

/// What happens the moment a transcript is ready. Pure so the rule is tested
/// directly; `dispatchJob` follows it.
enum DictationReadyPolicy {
    struct Plan: Equatable {
        /// Copy to the clipboard before any delivery (Settings → "Also copy
        /// each transcript"). Never restored afterwards: a timed clipboard
        /// restore interferes with other apps' copy/paste.
        let copyToClipboard: Bool
        /// Run the guarded delivery into the captured target. False finishes
        /// the job as delivered with no delivery attempt.
        let deliver: Bool
    }

    /// An unknown mode (a newer manifest) keeps today's delivering behaviour.
    static func plan(insertionMode: String, autoCopy: Bool) -> Plan {
        Plan(copyToClipboard: autoCopy, deliver: insertionMode != DictationInsertionMode.none)
    }
}

/// How a dictation job ended, as told to a control call waiting on it.
enum DictationJobOutcome: Equatable {
    /// Typed in, pasted, left on the clipboard because macOS blocked every paste
    /// path (`.copied`), or kept in history only by request (`.none`).
    case delivered(DictationDelivery)
    /// Held for an explicit Insert: the target could not be proven.
    case held(reason: String)
    case failed(message: String)
    case cancelled
    case noSpeech

    init(_ outcome: Services.InsertionOutcome) {
        switch outcome {
        case .insertedViaAX: self = .delivered(.inserted)
        case .pastedViaClipboard: self = .delivered(.pasted)
        case .copiedOnly: self = .delivered(.copied)
        case .needsManualInsert(let reason): self = .held(reason: reason)
        }
    }
}

/// Wire values of a delivered transcript (`delivery` / `outcome` in control
/// results).
enum DictationDelivery: String, Equatable {
    case none, inserted, pasted, copied
}

struct DictationJobReport: Equatable {
    let id: UUID
    let outcome: DictationJobOutcome
    /// The transcript, when one was produced (nil for failures, no speech and
    /// most cancellations).
    let transcript: String?
}

/// Control calls waiting on dictation jobs (`dictation stop --wait`,
/// `jobs insert`). Main thread only. One-shot: a job's watchers are dropped
/// once it reports an outcome, so a later retry or Insert needs a new watch.
final class DictationJobWatchers {
    private struct Watcher {
        let onState: (DictationJobState) -> Void
        let onOutcome: (DictationJobReport) -> Void
    }

    private var watchers: [UUID: [Watcher]] = [:]

    func watch(_ id: UUID,
               onState: @escaping (DictationJobState) -> Void = { _ in },
               onOutcome: @escaping (DictationJobReport) -> Void) {
        watchers[id, default: []].append(Watcher(onState: onState, onOutcome: onOutcome))
    }

    func isWatching(_ id: UUID) -> Bool { watchers[id] != nil }

    /// A watched job moved to `state` (queued → transcribing → ready …).
    func stateChanged(_ id: UUID, to state: DictationJobState) {
        for watcher in watchers[id] ?? [] { watcher.onState(state) }
    }

    /// A watched job reached an outcome; its watchers are told once and dropped.
    func finished(_ report: DictationJobReport) {
        guard let list = watchers.removeValue(forKey: report.id) else { return }
        for watcher in list { watcher.onOutcome(report) }
    }
}

/// Shared transition and retention rules for the shipping queue and its tests.
/// A retryable failure is deliberately not a cleanup boundary.
enum DictationLifecycle {
    /// A failed history-only job that already has its transcript: only saving
    /// it to Recent failed, so a retry saves again instead of transcribing.
    static func retrySavesHistory(_ job: DictationJob) -> Bool {
        job.state == .failed && job.insertionMode == DictationInsertionMode.none && job.transcript != nil
    }

    static func failed(_ job: DictationJob, error: String) -> DictationJob {
        var failed = job
        failed.state = .failed
        failed.error = error
        return failed
    }

    /// Ready transcripts that may be delivered automatically now: held only
    /// because the mic was busy. Never one awaiting an explicit Insert, and
    /// never one whose delivery (or Insert) is already running off main: the
    /// job stays `.ready` during that window, so without `inFlight` a
    /// recording that ends, or a cancel, would paste the same text twice.
    static func autoDeliverable(_ jobs: [DictationJob], inFlight: Set<UUID>) -> [DictationJob] {
        jobs.filter {
            $0.state == .ready && !$0.needsManualInsert && $0.transcript != nil && !inFlight.contains($0.id)
        }
    }

    static func hasRetryableSource(
        _ job: DictationJob,
        fileExists: (String) -> Bool
    ) -> Bool {
        fileExists(job.audioPath) || job.nativePath.map(fileExists) == true
    }

    static func requiresNormalization(
        _ job: DictationJob,
        fileExists: (String) -> Bool
    ) -> Bool {
        job.nativePath.map(fileExists) == true
    }

    static func retrying(
        _ job: DictationJob,
        fileExists: (String) -> Bool
    ) -> DictationJob? {
        guard job.state == .failed,
              hasRetryableSource(job, fileExists: fileExists) else { return nil }
        return DictationJob(
            id: job.id, state: .queued, audioPath: job.audioPath,
            nativePath: job.nativePath, model: job.model, language: job.language,
            targetPID: job.targetPID, targetName: job.targetName,
            targetBundleID: job.targetBundleID, insertionMode: job.insertionMode,
            createdAt: job.createdAt, transcript: nil, error: nil,
            canceller: TranscriptionCanceller(), targetWindow: job.targetWindow,
            capturedFingerprint: job.capturedFingerprint)
    }

    static func cleanupSource(
        for job: DictationJob,
        reason: DictationTerminalReason,
        fileManager: FileManager = .default
    ) {
        switch reason {
        case .success, .discard:
            try? fileManager.removeItem(atPath: job.audioPath)
            if let nativePath = job.nativePath {
                try? fileManager.removeItem(atPath: nativePath)
            }
        }
    }
}

extension STTState {
    /// Derive the single UI/icon state from the mic + the job queue. The mic is
    /// inherently single (one input device), so `.recording` wins; otherwise any
    /// active job means `.transcribing`; else `.idle`. Keeping this pure makes the
    /// decoupled state machine unit-testable without AVFoundation.
    static func summarize(isRecording: Bool, jobs: [DictationJob]) -> STTState {
        if isRecording { return .recording }
        if jobs.contains(where: { $0.state.isActive }) { return .transcribing }
        return .idle
    }
}

/// Restart-recovery cleanup policy. Pure so the retention
/// rule is unit-testable without a filesystem or a live `VoiceAppState` — the
/// shipping sweep in `recoverDictationJobs` calls this directly, so a test of
/// this function tests the real behavior, not a parallel copy.
enum DictationRecovery {
    /// A failed capture with no transcript and no recorded frames has nothing
    /// to retry. Check both sources: selected-device recordings may only have
    /// a native WAV, and even a header-only WAV occupies space on disk.
    static func isEmptyCaptureFailure(_ snapshot: DictationJobSnapshot, fileManager: FileManager) -> Bool {
        guard snapshot.captureFailure != nil, snapshot.transcript == nil else { return false }
        return [snapshot.audioPath, snapshot.nativePath].compactMap { $0 }.allSatisfy { path in
            do {
                let attributes = try fileManager.attributesOfItem(atPath: path)
                guard attributes[.type] as? FileAttributeType == .typeRegular else { return false }
                if (attributes[.size] as? NSNumber)?.int64Value == 0 { return true }
                // An unreadable nonempty file is not evidence of zero frames.
                return Services.audioFileSeconds(path) == 0
            } catch let error as CocoaError {
                return error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
            } catch {
                return false
            }
        }
    }

    static func snapshotsToPersist(
        jobs: [DictationJob],
        fileExists: (String) -> Bool
    ) -> [DictationJobSnapshot] {
        jobs
            .filter { $0.state.isActive || $0.state == .ready || $0.state == .failed }
            .filter {
                fileExists($0.audioPath) || $0.nativePath.map(fileExists) == true
            }
            .map(\.snapshot)
    }

    /// A history-only job (`voice-hub dictation stop` without `--insert`) that
    /// had already been transcribed before the restart. It is finished into
    /// Recent on recovery instead of being offered for Insert: such a job is
    /// never typed into another app.
    static func finishesIntoHistory(_ snapshot: DictationJobSnapshot) -> Bool {
        snapshot.transcript != nil && snapshot.insertionMode == DictationInsertionMode.none
    }

    /// Given the manifest `snapshots` and the audio files currently in the
    /// recordings directory (`filesOnDisk`, absolute paths), decide what to keep
    /// and what to delete:
    /// - **keptAudio**: a snapshot whose source file still exists (recoverable).
    /// - **sweep**: any file on disk no surviving snapshot references (orphan) —
    ///   including files whose snapshot is gone from the manifest entirely.
    static func sweepPlan(snapshots: [DictationJobSnapshot],
                          filesOnDisk: [String]) -> (keptAudio: Set<String>, sweep: [String]) {
        let present = Set(filesOnDisk)
        let referenced = snapshots.flatMap { snapshot in
            [snapshot.audioPath, snapshot.nativePath].compactMap { $0 }
        }
        let keptAudio = Set(referenced.filter(present.contains))
        let sweep = filesOnDisk.filter { !keptAudio.contains($0) }
        return (keptAudio, sweep)
    }
}
