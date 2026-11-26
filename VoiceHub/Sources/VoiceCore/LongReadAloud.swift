import Foundation

/// #38 (owner, 2026-11-10): local read-aloud has no length cap. Long text is
/// read in parts, in order: part N+1 is synthesized while part N plays, so
/// speech starts after the first (short) part instead of after the whole text.
enum LongReadAloud {
    /// Texts longer than this take the parts path; shorter ones keep the
    /// one-shot path exactly as before.
    static let partCharacters = 3_000
    /// The first part is short so speech starts within seconds.
    static let firstPartCharacters = 500
    /// Parts synthesized ahead of playback (bounds temporary disk use).
    static let lookAhead = 2
    /// Sanity bound for one local request (about 15 hours of speech).
    static let maximumCharacters = 1_000_000

    static func accepts(_ text: String) -> Bool {
        text.count <= maximumCharacters && text.utf8.count <= maximumCharacters * 4
    }

    static func needsParts(_ text: String) -> Bool { text.count > partCharacters }

    /// Every source character exactly once, in order: a short first part, then
    /// parts of at most `partCharacters`.
    static func parts(of text: String) -> [String] {
        guard needsParts(text) else { return text.isEmpty ? [] : [text] }
        let head = Services.splitTTSChunks(text: text, maxCharacters: firstPartCharacters)
        guard let first = head.first else { return [] }
        let rest = String(text.dropFirst(first.count))
        return [first] + Services.splitTTSChunks(text: rest, maxCharacters: partCharacters)
    }

    /// How one part is played. The server API has no speed control, so speech
    /// made on a speech server is played at the request's Speed (as for a short text);
    /// this Mac's speech was synthesized at that Speed and is played as it is.
    static func playbackPlan(path: String, madeOnServer: Bool, snapshot: ReadAloudSnapshot) -> ServerPlaybackPlan {
        ServerReadAloud.playbackPlan(path: path, speed: madeOnServer ? snapshot.speed : TTSSpeed.normal,
                                 outputDeviceUID: snapshot.outputDeviceUID)
    }
}

/// Speech servers + #38: where the parts of one long read are made.
///
/// With the speech servers selected the parts go to it one by one, in order. At the
/// first part it cannot make (down, too slow, refused, bad answer, or the user
/// switched to This Mac) that part and every later part are made on this Mac,
/// with the same engine, voice and speed. Reasons for not going back to the server:
/// - a dead or refusing server is asked once per read, not once per part, so the
///   read goes on without the connect wait before every part;
/// - the fallback is counted once per read, like a short text;
/// - the read does not switch machines back and forth mid-text.
/// If the server fails and this Mac has no backup for the engine, the read stops
/// with the server notice; parts already played stay played.
final class LongReadPartSource {
    enum Outcome: Equatable {
        /// Speech for the part, and whether a speech server made it.
        case speech(Data, madeOnServer: Bool)
        /// This Mac could not synthesize the part.
        case failed
        /// The server failed and this Mac has no backup for the engine.
        case backupMissing
        /// Stopped while the server worked on the part.
        case cancelled
    }

    private let lock = NSLock()
    private var serverInUse: Bool
    private var backupMissingFlag = false

    init(routesToServer: Bool) { serverInUse = routesToServer }

    /// Whether the next part is asked of a speech server.
    var usesServer: Bool { lock.lock(); defer { lock.unlock() }; return serverInUse }
    /// The read stopped because the server failed with no backup on this Mac.
    var backupWasMissing: Bool { lock.lock(); defer { lock.unlock() }; return backupMissingFlag }

    /// Makes one part. `gx` asks a speech server (it may block); `backupInstalled`
    /// says whether this Mac has the engine; `local` synthesizes on this Mac.
    func make(_ part: String,
              gx: (String) -> ServerAttempt<Data>,
              backupInstalled: () -> Bool,
              local: (String) -> Data?) -> Outcome {
        if usesServer {
            switch gx(part) {
            case .done(let wav):
                return .speech(wav, madeOnServer: true)
            case .cancelled:
                return .cancelled
            case .useThisMac:
                lock.lock(); serverInUse = false; lock.unlock()
                guard backupInstalled() else {
                    lock.lock(); backupMissingFlag = true; lock.unlock()
                    return .backupMissing
                }
            }
        }
        guard let wav = local(part) else { return .failed }
        return .speech(wav, madeOnServer: false)
    }
}

/// Hand-off between the part synthesizer and the player of one long read.
/// Thread-safe; `cancel()` wakes every waiter.
final class LongReadSession {
    private let condition = NSCondition()
    /// nil = that part failed to synthesize.
    private var queue: [(url: URL, madeOnServer: Bool)?] = []
    private var finishedProducing = false
    private var cancelledFlag = false
    private var pausedFlag = false

    var isCancelled: Bool { condition.lock(); defer { condition.unlock() }; return cancelledFlag }
    var isPaused: Bool { condition.lock(); defer { condition.unlock() }; return pausedFlag }

    func cancel() {
        condition.lock(); cancelledFlag = true; condition.broadcast(); condition.unlock()
    }

    func setPaused(_ paused: Bool) {
        condition.lock(); pausedFlag = paused; condition.broadcast(); condition.unlock()
    }

    /// Producer: wait until fewer than `ahead` parts are waiting. False once cancelled.
    func waitForRoom(ahead: Int) -> Bool {
        condition.lock(); defer { condition.unlock() }
        while !cancelledFlag && queue.count >= ahead { condition.wait() }
        return !cancelledFlag
    }

    /// Producer: hand over the next part (nil when its synthesis failed), and
    /// whether a speech server made it (it is then played at the request's Speed).
    func push(_ part: URL?, madeOnServer: Bool = false) {
        condition.lock()
        queue.append(part.map { (url: $0, madeOnServer: madeOnServer) })
        condition.broadcast()
        condition.unlock()
    }

    func finishProducing() {
        condition.lock(); finishedProducing = true; condition.broadcast(); condition.unlock()
    }

    enum Next: Equatable { case part(URL, madeOnServer: Bool = false), failed, done, cancelled }

    /// Player: the next part, in order, after any pause. Blocks until ready.
    func next() -> Next {
        condition.lock(); defer { condition.unlock() }
        while !cancelledFlag && (pausedFlag || (queue.isEmpty && !finishedProducing)) { condition.wait() }
        if cancelledFlag { return .cancelled }
        guard !queue.isEmpty else { return .done }
        guard let part = queue.removeFirst() else { return .failed }
        condition.broadcast()
        return .part(part.url, madeOnServer: part.madeOnServer)
    }

    /// Parts never played (cancel or failure): their files are removed.
    func drainUnplayed() -> [URL] {
        condition.lock(); defer { condition.unlock() }
        let left = queue.compactMap { $0?.url }
        queue.removeAll(); condition.broadcast()
        return left
    }
}
