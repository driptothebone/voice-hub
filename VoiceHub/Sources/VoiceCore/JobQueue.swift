import Foundation

/// A small in-process job queue for the network server (`VoiceModelsServer`).
///
/// WHY this exists: the server used to dispatch every model call onto ONE serial
/// queue, so concurrent callers single-filed and a job that waited too long would
/// outlive its caller's HTTP timeout — the caller gave up, we synthesized anyway,
/// then wrote the result into a dead socket. The job was silently lost.
///
/// This queue fixes that two ways:
///  1. Every request becomes a `VoiceJob` with a stable id, lifecycle, and timing
///     logged — so nothing is ever invisible. A caller can submit async (gets an
///     id back immediately, polls for the result) so a slow queue can never lose
///     its delivery.
///  2. Concurrency is budgeted PER ENGINE (`caps`), not globally. The light TTS
///     engines (Kokoro/Piper) can run a couple at once so a backlog drains
///     faster; Whisper stays at 1 because large-v3 is RAM/GPU heavy on 16 GB.
///
/// All engines here are spawned per-call as independent subprocesses, so "run a
/// second instance" is literally just allowing a second dispatch — there is no
/// persistent worker to manage. `caps` is the whole concurrency story.
enum JobEngine: String { case whisper, kokoro, piper }

enum JobKind: String { case stt, tts }

enum JobState: String { case queued, running, done, failed }

/// What a job's `work` closure returns. TTS jobs fill `data`+`contentType`
/// (the audio); STT jobs fill `text`. Either sets `error` on failure.
struct JobOutcome {
    var data: Data?
    var contentType: String?
    var text: String?
    var error: String?
}

/// Immutable view of a job. Mutable `VoiceJob` instances never escape
/// `JobManager.lock`, so HTTP polling and completion callbacks cannot race the
/// worker that updates a job.
struct VoiceJobSnapshot {
    let id: String
    let kind: JobKind
    let engine: JobEngine
    /// The API key id that submitted the job; nil for same-Mac callers that
    /// need no key (whatever key they sent) and the control channel. Key
    /// callers may poll only their own jobs.
    let owner: String?
    let createdAt: Date
    let state: JobState
    let startedAt: Date?
    let finishedAt: Date?
    let resultData: Data?
    let resultContentType: String?
    let text: String?
    let error: String?

    var elapsedMs: Int {
        guard let startedAt, let finishedAt else { return 0 }
        return Int(finishedAt.timeIntervalSince(startedAt) * 1000)
    }
}

final class VoiceJob {
    let id: String
    let kind: JobKind
    let engine: JobEngine
    let owner: String?
    let createdAt: Date
    let estimatedBytes: Int
    fileprivate var work: (() -> JobOutcome)?
    fileprivate var onComplete: ((VoiceJobSnapshot) -> Void)?

    // Mutated only under JobManager.lock.
    fileprivate(set) var state: JobState = .queued
    fileprivate(set) var startedAt: Date?
    fileprivate(set) var finishedAt: Date?
    fileprivate(set) var resultData: Data?
    fileprivate(set) var resultContentType: String?
    fileprivate(set) var text: String?
    fileprivate(set) var error: String?

    fileprivate init(id: String, kind: JobKind, engine: JobEngine, owner: String?, now: Date,
                     estimatedBytes: Int,
                     work: @escaping () -> JobOutcome, onComplete: ((VoiceJobSnapshot) -> Void)?) {
        self.id = id
        self.kind = kind
        self.engine = engine
        self.owner = owner
        self.createdAt = now
        self.estimatedBytes = estimatedBytes
        self.work = work
        self.onComplete = onComplete
    }

    fileprivate var snapshot: VoiceJobSnapshot {
        VoiceJobSnapshot(
            id: id, kind: kind, engine: engine, owner: owner, createdAt: createdAt,
            state: state, startedAt: startedAt, finishedAt: finishedAt,
            resultData: resultData, resultContentType: resultContentType,
            text: text, error: error)
    }
}

final class JobManager {
    private let lock = NSLock()
    let whisperRetrySlot = WhisperRetrySlot()
    private var jobs: [String: VoiceJob] = [:]
    private var pending: [VoiceJob] = []                 // FIFO
    private var running: [JobEngine: Int] = [:]
    private let caps: [JobEngine: Int]
    private let maximumPendingJobs: Int
    private let maximumPendingPerEngine: Int
    private let maximumQueuedBytes: Int
    private let maximumTrackedJobs: Int
    private let maximumRetainedResultBytes: Int
    /// Concurrent — actual parallelism is bounded by `caps`, not this queue.
    private let exec = DispatchQueue(label: "voicehub.jobs.exec", attributes: .concurrent)
    private let log: (String) -> Void
    /// How long a finished job's result is retrievable before eviction.
    private let resultTTL: TimeInterval
    private var cleanupTimer: DispatchSourceTimer?

    init(caps: [JobEngine: Int],
         maximumPendingJobs: Int = 32,
         maximumPendingPerEngine: Int = 16,
         maximumQueuedBytes: Int = 512 * 1024 * 1024,
         maximumTrackedJobs: Int = 128,
         maximumRetainedResultBytes: Int = 256 * 1024 * 1024,
         resultTTL: TimeInterval = 300,
         cleanupInterval: TimeInterval = 30,
         log: @escaping (String) -> Void = { _ in }) {
        self.caps = caps
        self.maximumPendingJobs = maximumPendingJobs
        self.maximumPendingPerEngine = maximumPendingPerEngine
        self.maximumQueuedBytes = maximumQueuedBytes
        self.maximumTrackedJobs = maximumTrackedJobs
        self.maximumRetainedResultBytes = maximumRetainedResultBytes
        self.log = log
        self.resultTTL = resultTTL
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + cleanupInterval, repeating: cleanupInterval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock(); defer { self.lock.unlock() }
            self.evictExpiredLocked()
        }
        cleanupTimer = timer
        timer.resume()
    }

    deinit { cleanupTimer?.cancel() }

    /// Enqueue a job. Returns immediately; the work runs when its engine has a
    /// free slot. `onComplete` (used for synchronous callers) fires once the job
    /// reaches `.done`/`.failed`. The immutable result stays retrievable via
    /// `snapshot(id:)` for `resultTTL` regardless of whether anyone is waiting.
    /// `owner` is the submitting API key caller's id (nil for `.local` and
    /// `.control` callers).
    @discardableResult
    func submit(kind: JobKind, engine: JobEngine,
                owner: String? = nil,
                estimatedBytes: Int = 0,
                work: @escaping () -> JobOutcome,
                onComplete: ((VoiceJobSnapshot) -> Void)? = nil) -> VoiceJobSnapshot? {
        let byteCost = max(0, estimatedBytes)
        let job = VoiceJob(id: UUID().uuidString, kind: kind, engine: engine, owner: owner,
                           now: Date(), estimatedBytes: byteCost,
                           work: work, onComplete: onComplete)
        let admitted: (Int, VoiceJobSnapshot)? = {
            lock.lock(); defer { lock.unlock() }
            evictExpiredLocked()
            trimRetainedResultsLocked()
            while jobs.count >= maximumTrackedJobs {
                guard let oldest = jobs.values
                    .filter({ $0.finishedAt != nil })
                    .min(by: { ($0.finishedAt ?? .distantFuture) < ($1.finishedAt ?? .distantFuture) }) else {
                    break
                }
                jobs[oldest.id] = nil
            }
            let enginePending = pending.reduce(0) { $0 + ($1.engine == engine ? 1 : 0) }
            let queuedBytes = jobs.values.filter { $0.work != nil }.reduce(0) { $0 + $1.estimatedBytes }
            guard pending.count < maximumPendingJobs,
                  enginePending < maximumPendingPerEngine,
                  byteCost <= maximumQueuedBytes - min(queuedBytes, maximumQueuedBytes),
                  jobs.count < maximumTrackedJobs else {
                return nil
            }
            if engine == .whisper { whisperRetrySlot.admit() }
            jobs[job.id] = job
            pending.append(job)
            return (pending.count, job.snapshot)
        }()
        guard let (pendingCount, submittedSnapshot) = admitted else {
            log("job rejected kind=\(kind.rawValue) engine=\(engine.rawValue): queue capacity")
            return nil
        }
        log("job \(short(job.id)) enqueued kind=\(kind.rawValue) engine=\(engine.rawValue) pending=\(pendingCount)")
        pump()
        return submittedSnapshot
    }

    func snapshot(id: String) -> VoiceJobSnapshot? {
        lock.lock(); defer { lock.unlock() }
        evictExpiredLocked()
        return jobs[id]?.snapshot
    }

    /// Read status and queue position under one lock for a coherent HTTP reply.
    func snapshotWithQueuePosition(id: String) -> (snapshot: VoiceJobSnapshot, queuePosition: Int?)? {
        lock.lock(); defer { lock.unlock() }
        evictExpiredLocked()
        guard let job = jobs[id] else { return nil }
        return (job.snapshot, pending.firstIndex(where: { $0.id == id }))
    }

    /// Snapshot for the `/jobs` debug endpoint.
    func summary() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        evictExpiredLocked()
        let runningCounts = running.filter { $0.value > 0 }
            .reduce(into: [String: Int]()) { $0[$1.key.rawValue] = $1.value }
        return [
            "pending": pending.count,
            "running": runningCounts,
            "tracked": jobs.count,
            "caps": caps.reduce(into: [String: Int]()) { $0[$1.key.rawValue] = $1.value },
        ]
    }

    // MARK: - Scheduling

    /// Start as many pending jobs as the per-engine caps allow. Safe to call
    /// repeatedly (on submit and on every completion).
    private func pump() {
        var toRun: [VoiceJob] = []
        lock.lock()
        var i = 0
        while i < pending.count {
            let j = pending[i]
            let cap = caps[j.engine] ?? 1
            if (running[j.engine] ?? 0) < cap {
                running[j.engine, default: 0] += 1
                j.state = .running
                j.startedAt = Date()
                pending.remove(at: i)
                toRun.append(j)
            } else {
                i += 1
            }
        }
        lock.unlock()

        for j in toRun {
            log("job \(short(j.id)) started engine=\(j.engine.rawValue)")
            exec.async { [weak self] in
                let outcome = j.work!()
                self?.complete(j, outcome)
            }
        }
    }

    private func complete(_ j: VoiceJob, _ outcome: JobOutcome) {
        lock.lock()
        j.work = nil // Release uploaded input captures before publishing completion.
        j.finishedAt = Date()
        let outputBytes = (outcome.data?.count ?? 0) + (outcome.text?.utf8.count ?? 0)
        if let err = outcome.error {
            j.state = .failed
            j.error = err
        } else if outputBytes > maximumRetainedResultBytes {
            j.state = .failed
            j.error = "job result too large"
        } else {
            j.state = .done
            j.resultData = outcome.data
            j.resultContentType = outcome.contentType
            j.text = outcome.text
        }
        if j.engine == .whisper { whisperRetrySlot.finish() }
        running[j.engine] = max(0, (running[j.engine] ?? 1) - 1)
        let cb = j.onComplete
        j.onComplete = nil
        let snapshot = j.snapshot
        trimRetainedResultsLocked()
        lock.unlock()

        let detail = snapshot.state == .failed ? "error=\(snapshot.error ?? "?")"
            : (snapshot.kind == .stt ? "chars=\(snapshot.text?.count ?? 0)" : "bytes=\(snapshot.resultData?.count ?? 0)")
        log("job \(short(snapshot.id)) \(snapshot.state.rawValue) engine=\(snapshot.engine.rawValue) \(snapshot.elapsedMs)ms \(detail)")
        cb?(snapshot)
        pump()
    }

    /// Drop finished jobs whose result has aged past the TTL. Called under lock.
    private func evictExpiredLocked() {
        let now = Date()
        let stale = jobs.values.filter {
            guard let finishedAt = $0.finishedAt else { return false }
            return now.timeIntervalSince(finishedAt) > resultTTL
        }
        for j in stale { jobs[j.id] = nil }
    }

    /// Bound retained output memory and total tracked metadata independently of
    /// the time-based TTL. Running and queued jobs are never evicted.
    private func trimRetainedResultsLocked() {
        func retainedBytes() -> Int {
            jobs.values.reduce(0) {
                $0 + ($1.resultData?.count ?? 0) + ($1.text?.utf8.count ?? 0)
            }
        }
        while jobs.count > maximumTrackedJobs || retainedBytes() > maximumRetainedResultBytes {
            guard let oldest = jobs.values
                .filter({ $0.finishedAt != nil })
                .min(by: { ($0.finishedAt ?? .distantFuture) < ($1.finishedAt ?? .distantFuture) }) else {
                break
            }
            jobs[oldest.id] = nil
        }
    }

    private func short(_ id: String) -> String { String(id.prefix(8)) }
}
