import Foundation

// Speech-engine launchers shared by the macOS app and the headless Linux
// server: whisper.cpp, FFmpeg normalization, Kokoro and Piper subprocesses.
// Foundation only. The macOS UI parts of `Services` (selection capture,
// playback control, transcript delivery, audio devices) are in Services.swift.

/// Thread-safe handle that lets the UI abort an in-flight transcription. The
/// transcription runs on a background queue and spawns whisper-cli/ffmpeg child
/// processes one at a time; `register` tracks the live process so `cancel` can
/// terminate it immediately (and short-circuit the cancellation checks that the
/// transcribe pipeline polls between chunks).
final class TranscriptionCanceller {
    private let lock = NSLock()
    private var cancelled = false
    private var current: Process?

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    /// Track a process about to be launched. Returns false if cancel already
    /// fired, in which case the caller should skip launching entirely. We never
    /// terminate here — the process isn't running yet and terminate() on an
    /// unlaunched Process raises.
    @discardableResult
    func register(_ process: Process) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if cancelled { return false }
        current = process
        return true
    }

    /// Forget the current process once it has exited normally.
    func clear() {
        lock.lock(); defer { lock.unlock() }
        current = nil
    }

    /// Mark cancelled and terminate the live child process if it's running.
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        if current?.isRunning == true { current?.terminate() }
        current = nil
    }
}

/// An absolute, monotonic cutoff for speculative work, not for the primary
/// decode. A retry timeout is not cancellation: return the completed first pass.
struct WhisperRetryBudget {
    let deadline: TimeInterval
    let slot: WhisperRetrySlot?

    static func local(submittedAt: TimeInterval = ProcessInfo.processInfo.systemUptime,
                      slot: WhisperRetrySlot? = nil) -> Self {
        Self(deadline: submittedAt + ServerRoutingBudget.standard.sttMaximum, slot: slot)
    }

    static func server(submittedAt: TimeInterval, audioBytes: Int, slot: WhisperRetrySlot) -> Self {
        Self(deadline: submittedAt + ServerRoutingBudget.standard.transcription(audioBytes: audioBytes), slot: slot)
    }

    // Leave time for terminating a helper and publishing/polling the job.
    var cutoff: TimeInterval { deadline - 1 }

    func permitsRetry(firstPassSeconds: TimeInterval,
                      at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        // The chunks together re-decode the whole clip. Estimate from this
        // job, on this machine, instead of assuming a fixed real-time factor.
        cutoff - now > firstPassSeconds
    }
}

/// Shared by the API Whisper slot and desktop queue. Only the speculative
/// phase is registered here; a primary (including normal long-form chunks)
/// never gets a preemption handle. Keep the owner's slot until normal cleanup.
final class WhisperRetrySlot {
    private let lock = NSLock()
    private var admitted = 0
    private var retry: WhisperRetry?

    func admit() {
        lock.lock(); defer { lock.unlock() }
        admitted += 1
        retry?.preempt()
    }

    func finish() {
        lock.lock(); defer { lock.unlock() }
        admitted -= 1
    }

    func tryRetry<T>(cutoff: TimeInterval, _ work: (WhisperRetry) -> T) -> T? {
        lock.lock()
        guard admitted <= 1, retry == nil else { lock.unlock(); return nil }
        let attempt = WhisperRetry(cutoff: cutoff)
        retry = attempt
        lock.unlock()
        let result = work(attempt)
        lock.lock(); defer { lock.unlock() }
        retry = nil
        return attempt.isPreempted ? nil : result
    }
}

/// One latch for the whole retry. Closing stdin wakes its helper supervisor,
/// which owns TERM/KILL and reaping. Using EOF instead of a PID signal also
/// covers arrivals before the supervisor has installed its signal handlers.
final class WhisperRetry {
    private let lock = NSLock()
    private var preempted = false
    private var cancelPipe: FileHandle?
    let cutoff: TimeInterval

    init(cutoff: TimeInterval) { self.cutoff = cutoff }

    var isPreempted: Bool {
        lock.lock(); defer { lock.unlock() }
        return preempted
    }

    func launch(_ process: Process, run: () throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        guard !preempted else { throw Stopped() }
        let pipe = Pipe()
        process.standardInput = pipe
        try run()
        cancelPipe = pipe.fileHandleForWriting
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        closePipe()
    }

    func preempt() {
        lock.lock(); defer { lock.unlock() }
        preempted = true
        closePipe()
    }

    private func closePipe() {
        try? cancelPipe?.close()
        cancelPipe = nil
    }

    struct Stopped: Error {}
}

enum TranscriptionResult: Equatable, Sendable {
    case transcript(String)
    case noSpeech
    case failed(exitStatus: Int32?)
    case cancelled
}

/// Why a Kokoro Speak request produced no speech. `nil` from `classify` means
/// success or a deliberate Stop (the script exits 130/143 on INT/TERM).
enum KokoroSpeakFailure: Equatable, Sendable, CustomStringConvertible {
    /// Another Kokoro request still holds the live playback lock (exit 75).
    case busy
    /// The helper supervisor's wall-clock limit ended the request (exit 124).
    case timedOut
    case launchFailed
    case rejectedText
    case failed(Int32)

    static func classify(status: Int32, reason: Process.TerminationReason) -> KokoroSpeakFailure? {
        if reason == .uncaughtSignal { return nil }
        switch status {
        case 0, 130, 143: return nil
        case 75: return .busy
        case 124: return .timedOut
        default: return .failed(status)
        }
    }

    var description: String {
        switch self {
        case .busy: return "busy"
        case .timedOut: return "timed out"
        case .launchFailed: return "launch failed"
        case .rejectedText: return "text rejected"
        case .failed(let status): return "failed \(status)"
        }
    }
}

enum DesktopTranscriptionDisposition: Equatable, Sendable {
    case deliver(String)
    case finishSilently
    case failed(exitStatus: Int32?)
    case cancelled
}

enum Services {

    /// Where Services' own diagnostics are written. Each app sets this once at
    /// launch (Voice app → voicehub.log, Services app → voicehub-services.log).
    static var logPath = Paths.diagnosticLog

    static func appendDiagnostic(_ message: String) {
        Diagnostics.log(message, to: logPath)
    }

    /// Environment for spawned helper processes (TTS scripts, piper). When Voice
    /// Hub runs as a packaged .app, exposes the embedded VOICEHUB_HOME and
    /// prepends its bin/ to PATH so the bundled ffmpeg/whisper/mpv/python win
    /// over (absent) Homebrew. In dev, VOICEHUB_HOME is unset and PATH is the
    /// usual Homebrew-first list.
    static var subprocessEnv: [String: String] {
        var base = ProcessInfo.processInfo.environment
        // The helpers read Kokoro from the same models folder as the app (which
        // may be a non-default Application Support folder), never from the app.
        base["VOICEHUB_MODELS_ROOT"] = Paths.modelsRoot
        return subprocessEnvironment(baseEnvironment: base, bundleRoot: Paths.bundleRoot)
    }

    static func subprocessEnvironment(
        baseEnvironment: [String: String],
        bundleRoot: String?
    ) -> [String: String] {
        let allowed: Set<String> = ["HOME", "TMPDIR", "LANG", "LC_ALL", "VOICEHUB_HOME", "VOICEHUB_MODELS_ROOT",
            "VOICEHUB_KOKORO_MODEL", "VOICEHUB_KOKORO_VOICES", "VOICEHUB_FFMPEG", "VOICEHUB_MPV",
            "VOICEHUB_WHISPER_VAD"]
        var env = baseEnvironment.filter { allowed.contains($0.key) }
        if env["HOME", default: ""].isEmpty { env["HOME"] = Paths.home }
        if env["PATH", default: ""].isEmpty {
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        }
        // A bundled Python must not write __pycache__ into the signed app.
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["VOICEHUB_PLAYBACK_DIR"] = Paths.playbackDirectory
        if let root = bundleRoot {
            env["VOICEHUB_HOME"] = root
            env["PATH"] = "\(root)/bin:\(env["PATH"]!)"
        }
        return env
    }

    static let maximumAudioSeconds = 3_600.0
    static let maximumHelperFileBytes = 128 * 1024 * 1024
    /// Network /tts cap (#38): about 30 minutes of speech. Local read-aloud
    /// has its own, much higher bound (`LongReadAloud`).
    static let maximumTTSTextCharacters = 32_000
    static func acceptsTTSText(_ text: String) -> Bool {
        text.count <= maximumTTSTextCharacters && text.utf8.count <= maximumTTSTextCharacters * 4
    }

    /// Wall-clock budget for one whole synthesis: Kokoro needs about 52 s per
    /// 3,000 characters on the Mac mini, so 32,000 characters need ~9 minutes.
    static func synthesisDeadline(characters: Int) -> TimeInterval {
        min(1_800, max(300, Double(characters) * 0.04))
    }
    static let mediaInputOptions = ["-nostdin", "-protocol_whitelist", "file",
        "-format_whitelist", "wav,mp3,ogg,flac,mov,matroska,webm,aac,aiff,caf"]

    /// Run wrappers and native tools in a separately supervised process group.
    /// The supervisor bounds wall time, file growth and captured diagnostics.
    static func runBounded(_ process: Process, timeout: TimeInterval = 120,
                           retry: WhisperRetry? = nil) throws {
        guard let executable = process.executableURL else { throw CocoaError(.fileNoSuchFile) }
        var arguments = process.arguments ?? []
        if executable.path == Paths.ffmpeg {
            // Options are per input: add the allowlist before every -i.
            var bounded: [String] = []
            for argument in arguments {
                if argument == "-i" { bounded += mediaInputOptions }
                bounded.append(argument)
            }
            arguments = bounded
        }
        if executable.path == Paths.ffprobe {
            arguments = ["-protocol_whitelist", "file", "-format_whitelist",
                "wav,mp3,ogg,flac,mov,matroska,webm,aac,aiff,caf"] + arguments
        }
        var timeout = timeout
        if let retry {
            timeout = min(timeout, retry.cutoff - ProcessInfo.processInfo.systemUptime)
            guard timeout > 0 else { throw WhisperRetry.Stopped() }
        }
        let cancelMode = retry == nil ? [] : ["--cancel-on-stdin-eof"]
        process.arguments = ["-I", "-B", Paths.helperSupervisor] + cancelMode + [String(timeout),
            String(maximumHelperFileBytes), executable.path] + arguments
        process.executableURL = URL(fileURLWithPath: Paths.bundledPython ?? Paths.systemPython)
        process.environment = subprocessEnvironment(baseEnvironment: process.environment ?? subprocessEnv,
                                                     bundleRoot: Paths.bundleRoot)
        func launch() throws {
            #if os(Linux)
            try ProcessLaunch.run(process)
            #else
            try process.run()
            #endif
        }
        if let retry { try retry.launch(process, run: launch) }
        else { try launch() }
    }

    /// `voice` (raw Kokoro id) and `speed` (0.5–2.0) apply to this request only.
    /// Without them the script reads the selected voice from the config file
    /// and speaks at normal speed, exactly as before.
    /// `onFailure` runs on the main queue when the speak script could not run
    /// or exited unsuccessfully (never on success or on a user Stop), so the
    /// caller can end the "Generating" feedback instead of spinning forever.
    static func kokoroSpeakText(_ text: String, voice: String? = nil, speed: Double = 1.0,
                                onFailure: ((KokoroSpeakFailure) -> Void)? = nil) {
        func fail(_ reason: KokoroSpeakFailure) {
            guard let onFailure else { return }
            DispatchQueue.main.async { onFailure(reason) }
        }
        guard FileManager.default.isExecutableFile(atPath: Paths.voicehubSpeak) else {
            appendDiagnostic("Kokoro Speak: missing executable \(Paths.voicehubSpeak)")
            fail(.launchFailed)
            return
        }
        guard acceptsTTSText(text) else { fail(.rejectedText); return }
        DispatchQueue.global().async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: Paths.shell)
            proc.arguments = kokoroSpeakArguments(script: Paths.voicehubSpeak, config: Paths.kokoroConfig,
                                                  voice: voice, speed: speed)
            let input = Pipe()
            proc.standardInput = input
            proc.environment = subprocessEnv
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try runBounded(proc, timeout: 600)
                try input.fileHandleForWriting.write(contentsOf: Data(text.utf8))
                try? input.fileHandleForWriting.close()
                proc.waitUntilExit()
                if let reason = KokoroSpeakFailure.classify(status: proc.terminationStatus,
                                                            reason: proc.terminationReason) {
                    appendDiagnostic("Kokoro Speak: script exited status=\(proc.terminationStatus) (\(reason))")
                    fail(reason)
                }
            } catch {
                appendDiagnostic("Kokoro Speak: launch failed: \(error.localizedDescription)")
                fail(.launchFailed)
            }
        }
    }

    /// voicehub-speak.sh arguments: config, then the optional voice override
    /// and speed. Trailing optional arguments are left out when unused, so a
    /// default request runs the script exactly as it always has.
    static func kokoroSpeakArguments(script: String, config: String, voice: String?, speed: Double) -> [String] {
        var arguments = [script, config]
        let normal = TTSSpeed.isNormal(speed)
        if voice != nil || !normal { arguments.append(voice ?? "") }
        if !normal { arguments.append(TTSSpeed.argument(speed)) }
        return arguments
    }

    /// kokoro-synth.sh arguments: text file, output, config, voice override
    /// (empty = the configured voice) and, only when not normal, the speed.
    static func kokoroSynthArguments(script: String, textFile: String, output: String, config: String,
                                     voice: String?, speed: Double) -> [String] {
        var arguments = [script, textFile, output, config, voice ?? ""]
        if !TTSSpeed.isNormal(speed) { arguments.append(TTSSpeed.argument(speed)) }
        return arguments
    }

    /// Split long TTS input without dropping or reordering source characters.
    /// Boundaries are preferred near the size limit, but a pathological token is
    /// split at the hard limit so the Kokoro subprocess never receives an
    /// unbounded request.
    static func splitTTSChunks(text: String, maxCharacters: Int = 3_000) -> [String] {
        guard !text.isEmpty else { return [] }
        guard maxCharacters > 0, text.count > maxCharacters else { return [text] }

        let preferredBoundaries = Set<Character>(["\n", ".", "!", "?", ";", ":", ",", " ", "\t"])
        var chunks: [String] = []
        var start = text.startIndex

        while text.distance(from: start, to: text.endIndex) > maxCharacters {
            let hardEnd = text.index(start, offsetBy: maxCharacters)
            let candidate = text[start..<hardEnd]
            var split = hardEnd
            if let boundary = candidate.indices.reversed().first(
                where: { preferredBoundaries.contains(text[$0]) }
            ) {
                split = text.index(after: boundary)
            }
            if split == start { split = hardEnd }
            chunks.append(String(text[start..<split]))
            start = split
        }

        if start < text.endIndex { chunks.append(String(text[start..<text.endIndex])) }
        return chunks
    }

    /// Synthesize Kokoro TTS to one complete WAV in memory (no playback).
    /// Long text is synthesized in bounded chunks and recombined only after
    /// every chunk succeeds, so callers never receive a successful prefix.
    static func synthesizeKokoroWav(text: String, voice: String?, speed: Double = 1.0) -> Data? {
        guard acceptsTTSText(text) else { return nil }
        let deadline = Date().addingTimeInterval(synthesisDeadline(characters: text.count))
        let chunks = splitTTSChunks(text: text)
        guard !chunks.isEmpty else { return nil }
        var wavChunks: [Data] = []
        wavChunks.reserveCapacity(chunks.count)
        for (index, chunk) in chunks.enumerated() {
            guard Date() < deadline, let wav = synthesizeKokoroChunkWav(text: chunk, voice: voice, speed: speed,
                                                                        timeout: min(120, deadline.timeIntervalSinceNow)) else {
                appendDiagnostic("synth: chunk \(index + 1)/\(chunks.count) failed; discarding whole result")
                return nil
            }
            guard wavChunks.reduce(0, { $0 + $1.count }) + wav.count <= maximumHelperFileBytes else { return nil }
            wavChunks.append(wav)
        }
        if wavChunks.count == 1 { return wavChunks[0] }
        return concatenateWavChunks(wavChunks)
    }

    private static func synthesizeKokoroChunkWav(text: String, voice: String?, speed: Double,
                                                 timeout: TimeInterval) -> Data? {
        guard FileManager.default.isExecutableFile(atPath: Paths.voicehubSynth) else {
            appendDiagnostic("synth: missing executable \(Paths.voicehubSynth)")
            return nil
        }
        let txt = NSTemporaryDirectory().appending("voicehub-synth-\(UUID().uuidString).txt")
        let out = NSTemporaryDirectory().appending("voicehub-synth-\(UUID().uuidString).wav")
        // Capture the script's stderr to a file (not a Pipe) so a verbose
        // onnxruntime/espeak failure can't deadlock waitUntilExit by filling a
        // pipe buffer; on failure we log its tail so the cause is never invisible.
        let errLog = NSTemporaryDirectory().appending("voicehub-synth-err-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: errLog, contents: nil)
        defer {
            try? FileManager.default.removeItem(atPath: txt)
            try? FileManager.default.removeItem(atPath: out)
            try? FileManager.default.removeItem(atPath: errLog)
        }
        do { try text.write(toFile: txt, atomically: true, encoding: .utf8) }
        catch { appendDiagnostic("synth: write text failed: \(error.localizedDescription)"); return nil }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Paths.shell)
        proc.arguments = kokoroSynthArguments(script: Paths.voicehubSynth, textFile: txt, output: out,
                                              config: Paths.kokoroConfig, voice: voice, speed: speed)
        proc.environment = subprocessEnv
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle(forWritingAtPath: errLog) ?? FileHandle.nullDevice
        do { try runBounded(proc, timeout: timeout) }
        catch { appendDiagnostic("synth: launch failed: \(error.localizedDescription)"); return nil }
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let data = try? Data(contentsOf: URL(fileURLWithPath: out)), !data.isEmpty
        else {
            let stderrTail = (try? String(contentsOfFile: errLog, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines).suffix(1000) ?? ""
            let chars = text.count
            appendDiagnostic("synth: FAILED status=\(proc.terminationStatus) textchars=\(chars) stderr=\(stderrTail.isEmpty ? "(empty)" : String(stderrTail))")
            return nil
        }
        return data
    }

    /// Concatenate homogeneous PCM WAV chunks into one complete PCM WAV.
    /// ffmpeg validates every input and fails the whole operation on mismatch.
    static func concatenateWavChunks(_ chunks: [Data]) -> Data? {
        guard !chunks.isEmpty else { return nil }
        if chunks.count == 1 { return chunks[0] }
        guard FileManager.default.isExecutableFile(atPath: Paths.ffmpeg) else {
            appendDiagnostic("synth: ffmpeg missing; cannot combine \(chunks.count) chunks")
            return nil
        }

        let token = UUID().uuidString
        let inputs = chunks.indices.map {
            NSTemporaryDirectory().appending("voicehub-synth-\(token)-\($0).wav")
        }
        let output = NSTemporaryDirectory().appending("voicehub-synth-\(token)-combined.wav")
        defer {
            for path in inputs { try? FileManager.default.removeItem(atPath: path) }
            try? FileManager.default.removeItem(atPath: output)
        }
        do {
            for (data, path) in zip(chunks, inputs) {
                try data.write(to: URL(fileURLWithPath: path))
            }
        } catch {
            appendDiagnostic("synth: write chunk failed: \(error.localizedDescription)")
            return nil
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Paths.ffmpeg)
        var arguments = ["-y"]
        for path in inputs { arguments += ["-i", path] }
        let streams = chunks.indices.map { "[\($0):a]" }.joined()
        arguments += [
            "-filter_complex", "\(streams)concat=n=\(chunks.count):v=0:a=1[out]",
            "-map", "[out]", "-c:a", "pcm_s16le", output,
        ]
        proc.arguments = arguments
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do { try runBounded(proc) } catch {
            appendDiagnostic("synth: concat launch failed: \(error.localizedDescription)")
            return nil
        }
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let data = try? Data(contentsOf: URL(fileURLWithPath: output)), !data.isEmpty
        else {
            appendDiagnostic("synth: concat failed status=\(proc.terminationStatus)")
            return nil
        }
        return data
    }

    /// Normalize arbitrary incoming audio (wav/ogg/mp3/…) to the 16 kHz mono
    /// 16-bit WAV whisper.cpp expects. Used by the server's /stt before handing
    /// off to `transcribe` (which keeps the long-form chunking intact).
    /// Synthesize Piper TTS to a WAV in memory. Piper reads text on stdin and
    /// writes a wav to `-f`; voices are `<name>.onnx` (+`.json`) in the data dir.
    static func resolvePiperVoice(
        _ requested: String?,
        voicesDirectory: String = Paths.piperVoicesDir
    ) -> String? {
        let trimmed = requested?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolved = trimmed.isEmpty ? Paths.piperDefaultVoice : trimmed
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        guard resolved.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        let root = URL(fileURLWithPath: voicesDirectory, isDirectory: true)
        let model = root.appendingPathComponent("\(resolved).onnx").path
        let config = root.appendingPathComponent("\(resolved).onnx.json").path
        guard ModelCatalog.usableModelFile(model, expectedBytes: resolved == Paths.piperDefaultVoice ? ModelAssets.piperModel.bytes : nil),
              ModelCatalog.usableModelFile(config, expectedBytes: resolved == Paths.piperDefaultVoice ? ModelAssets.piperConfig.bytes : nil),
              let data = FileManager.default.contents(atPath: config),
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
        else { return nil }
        return resolved
    }

    static func availablePiperVoices(voicesDirectory: String = Paths.piperVoicesDir) -> [String] {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: voicesDirectory) else {
            return []
        }
        return files.compactMap { file -> String? in
            guard file.hasSuffix(".onnx") else { return nil }
            let name = String(file.dropLast(".onnx".count))
            return resolvePiperVoice(name, voicesDirectory: voicesDirectory)
        }.sorted()
    }

    /// The Python that runs `-m piper`: the bundled one when packaged, else the
    /// model store's venv. Console scripts are avoided everywhere: they bake an
    /// absolute interpreter path, which breaks when the bundle moves (and the
    /// .app path has spaces) or a venv is copied from another Mac (round 4: the
    /// dev venv's `piper` still pointed at the old laptop's home). A dangling
    /// interpreter symlink counts as missing, so Piper is not offered at all
    /// rather than offered and silent.
    static func piperPython(bundled: String? = Paths.bundled("python", "bin", "python3"),
                            venv: String = Paths.piperVenvPython) -> String? {
        let candidates = [bundled, venv].compactMap { $0 }
        return candidates.first { python in
            guard FileManager.default.isExecutableFile(atPath: python) else { return false }
            // Both our embedded runtime and standard venvs have site-packages
            // under lib/python*/. Reject a Python without the Piper module.
            let lib = URL(fileURLWithPath: python).deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("lib")
            let versions = (try? FileManager.default.contentsOfDirectory(atPath: lib.path)) ?? []
            return versions.filter { $0.hasPrefix("python") }.contains { version in
                let module = lib.appendingPathComponent("\(version)/site-packages/piper/__main__.py").path
                return FileManager.default.isReadableFile(atPath: module)
            }
        }
    }

    /// Piper's own `--length-scale` (verified in the installed piper-tts
    /// module) sets phoneme length: larger is slower. Speed scales the voice's
    /// configured value (`inference.length_scale`, default 1), so 2× speed is
    /// half its length. nil at normal speed: the command line stays unchanged.
    static func piperLengthScale(speed: Double, configLengthScale: Double) -> Double? {
        guard !TTSSpeed.isNormal(speed) else { return nil }
        let base = configLengthScale.isFinite && configLengthScale > 0 ? configLengthScale : 1
        return base / TTSSpeed.clamped(speed)
    }

    /// The voice's configured length scale, from `<voice>.onnx.json`.
    static func piperConfigLengthScale(voice: String, voicesDirectory: String = Paths.piperVoicesDir) -> Double {
        let url = URL(fileURLWithPath: voicesDirectory, isDirectory: true).appendingPathComponent("\(voice).onnx.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let inference = json["inference"] as? [String: Any],
              let scale = (inference["length_scale"] as? NSNumber)?.doubleValue else { return 1 }
        return scale
    }

    /// `python -m piper` arguments for one synthesis.
    static func piperArguments(voice: String, voicesDirectory: String, output: String, lengthScale: Double?) -> [String] {
        var arguments = ["-I", "-B", "-m", "piper", "-m", "\(voicesDirectory)/\(voice).onnx", "-f", output]
        if let lengthScale { arguments += ["--length-scale", String(format: "%.4f", lengthScale)] }
        return arguments
    }

    static func synthesizePiperWav(text: String, voice: String?, speed: Double = 1.0) -> Data? {
        guard acceptsTTSText(text) else { return nil }
        guard let v = resolvePiperVoice(voice) else {
            appendDiagnostic("piper: unknown or incomplete voice \(voice ?? Paths.piperDefaultVoice)")
            return nil
        }
        let out = NSTemporaryDirectory().appending("voicehub-piper-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(atPath: out) }

        let proc = Process()
        let stdin = Pipe()
        guard let python = piperPython() else {
            appendDiagnostic("piper: no working Python (bundled or \(Paths.piperVenvPython))")
            return nil
        }
        proc.executableURL = URL(fileURLWithPath: python)
        let lengthScale = piperLengthScale(speed: speed, configLengthScale: piperConfigLengthScale(voice: v))
        proc.arguments = piperArguments(voice: v, voicesDirectory: Paths.piperVoicesDir, output: out,
                                        lengthScale: lengthScale)
        proc.standardInput = stdin
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        proc.environment = subprocessEnv
        do { try runBounded(proc, timeout: max(120, Double(text.count) * 0.02)) } catch {
            appendDiagnostic("piper: launch failed: \(error.localizedDescription)")
            return nil
        }
        do { try stdin.fileHandleForWriting.write(contentsOf: Data(text.utf8)) }
        catch { proc.terminate() }
        try? stdin.fileHandleForWriting.close()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0, let data = try? Data(contentsOf: URL(fileURLWithPath: out)), !data.isEmpty else {
            appendDiagnostic("piper: no output (status=\(proc.terminationStatus))")
            return nil
        }
        return data
    }

    /// Encode a WAV blob to Ogg/Opus at 64 kbit/s, so
    /// callers can request `format=ogg`. Returns nil if ffmpeg is missing/fails.
    static func hasMP3Encoder() -> Bool {
        guard FileManager.default.isExecutableFile(atPath: Paths.ffmpeg) else { return false }
        let proc = Process()
        let output = Pipe()
        proc.executableURL = URL(fileURLWithPath: Paths.ffmpeg)
        proc.arguments = ["-hide_banner", "-encoders"]
        proc.standardOutput = output
        proc.standardError = FileHandle.nullDevice
        do { try runBounded(proc) } catch { return false }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return proc.terminationStatus == 0 && String(decoding: data, as: UTF8.self)
            .split(separator: "\n").contains(where: { $0.contains(" libmp3lame ") })
    }

    static func audioEncodingSpec(for format: String) -> (codec: String, container: String)? {
        ["aac": ("aac", "adts"), "flac": ("flac", "flac"),
         "pcm": ("pcm_s16le", "s16le"), "mp3": ("libmp3lame", "mp3")][format]
    }

    static func encodeAudio(wav: Data, format: String) -> Data? {
        guard let spec = audioEncodingSpec(for: format),
              FileManager.default.isExecutableFile(atPath: Paths.ffmpeg) else { return nil }
        let input = NSTemporaryDirectory().appending("voicehub-encode-\(UUID().uuidString).wav")
        let output = NSTemporaryDirectory().appending("voicehub-encode-\(UUID().uuidString).\(format)")
        defer { try? FileManager.default.removeItem(atPath: input); try? FileManager.default.removeItem(atPath: output) }
        do { try wav.write(to: URL(fileURLWithPath: input)) } catch { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Paths.ffmpeg)
        proc.arguments = ["-y", "-i", input, "-c:a", spec.0, "-f", spec.1, output]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do { try runBounded(proc) } catch { return nil }
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        return try? Data(contentsOf: URL(fileURLWithPath: output))
    }

    static func encodeOgg(wav: Data) -> Data? {
        guard FileManager.default.isExecutableFile(atPath: Paths.ffmpeg) else { return nil }
        let inPath = NSTemporaryDirectory().appending("voicehub-ogg-in-\(UUID().uuidString).wav")
        let outPath = NSTemporaryDirectory().appending("voicehub-ogg-\(UUID().uuidString).ogg")
        defer {
            try? FileManager.default.removeItem(atPath: inPath)
            try? FileManager.default.removeItem(atPath: outPath)
        }
        do { try wav.write(to: URL(fileURLWithPath: inPath)) } catch { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Paths.ffmpeg)
        proc.arguments = ["-y", "-i", inPath, "-c:a", "libopus", "-b:a", "64k", outPath]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do { try runBounded(proc) } catch { return nil }
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let data = try? Data(contentsOf: URL(fileURLWithPath: outPath)), !data.isEmpty
        else { return nil }
        return data
    }

    static func normalizeToWhisperWav(
        input: String,
        output: String,
        canceller: TranscriptionCanceller? = nil
    ) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: Paths.ffmpeg) else { return false }
        return runNormalizationCommand(
            executableURL: URL(fileURLWithPath: Paths.ffmpeg),
            arguments: ["-y", "-i", input, "-t", String(maximumAudioSeconds + 1), "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", "-fs", String(Int(maximumAudioSeconds + 1) * 32_000 + 4096), output],
            outputPath: output,
            canceller: canceller
        )
    }

    static func runNormalizationCommand(
        executableURL: URL,
        arguments: [String],
        outputPath: String,
        canceller: TranscriptionCanceller? = nil
    ) -> Bool {
        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = arguments
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        if let canceller, !canceller.register(proc) {
            try? FileManager.default.removeItem(atPath: outputPath)
            return false
        }
        do {
            try runBounded(proc)
        } catch {
            canceller?.clear()
            return false
        }
        proc.waitUntilExit()
        canceller?.clear()
        if canceller?.isCancelled == true {
            // A user discard may have unlinked the output while ffmpeg still had
            // it open. Delete once more after process exit to close that race.
            try? FileManager.default.removeItem(atPath: outputPath)
            return false
        }
        guard proc.terminationStatus == 0,
              let size = (try? FileManager.default.attributesOfItem(atPath: outputPath)[.size]) as? NSNumber,
              size.intValue <= Int(maximumAudioSeconds) * 32_000 + 1024 else {
            try? FileManager.default.removeItem(atPath: outputPath)
            return false
        }
        return true
    }

    static func setKokoroVoice(_ name: String) {
        let json: [String: String] = ["voice": name]
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: .prettyPrinted) else { return }
        DispatchQueue.global(qos: .utility).async {
            try? data.write(to: URL(fileURLWithPath: Paths.kokoroConfig))
        }
    }

    // MARK: - Direct STT (whisper-cli)

    /// `jobTag` (a dictation job's short id) is appended to this function's
    /// diagnostics so each line names the job it belongs to.
    static func transcribe(audioFile: String, model: STTModel, language: String,
                           canceller: TranscriptionCanceller? = nil,
                           jobTag: String? = nil,
                           retryBudget: WhisperRetryBudget = .local()) -> TranscriptionResult {
        func note(_ message: String) { appendDiagnostic(transcribeDiagnostic(message, jobTag: jobTag)) }
        let modelPath = "\(Paths.wisprModelsDir)/\(model.filename)"
        guard FileManager.default.fileExists(atPath: modelPath),
              FileManager.default.isExecutableFile(atPath: Paths.whisperCli),
              FileManager.default.isExecutableFile(atPath: Paths.whisperWrapper)
        else { return .failed(exitStatus: nil) }
        if canceller?.isCancelled == true { return .cancelled }

        guard audioDurationSeconds(audioFile) <= maximumAudioSeconds else { return .failed(exitStatus: nil) }
        let canceller: TranscriptionCanceller? = canceller ?? TranscriptionCanceller()
        let deadline = DispatchWorkItem { canceller?.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 600, execute: deadline)
        defer { deadline.cancel() }

        // Work on a disposable copy only when an exact-zero suffix can be
        // shortened. Do this before duration/chunk selection, so digital tail
        // padding cannot create extra decoder windows. Measurement/write errors
        // fail open to the unchanged input; never mutate a queued recording.
        let tailCopy = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicehub-stt-tail-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tailCopy) }
        let prepared = (try? DigitalSilenceTail.writeTrimmedCopy(
            input: URL(fileURLWithPath: audioFile), output: tailCopy)) == true
        let audioFile = prepared ? tailCopy.path : audioFile
        if canceller?.isCancelled == true { return .cancelled }

        // whisper.cpp can emit a plausible token for digital silence. Keep this
        // guard in the app as well as the pinned wrapper so package-manager and
        // custom CLI paths have the same safe behavior. Failure to measure is a
        // fail-open condition: real quiet speech must still reach the decoder.
        if isEffectivelySilent(audioFile) == true {
            note("effectively silent input; decoder skipped")
            return .noSpeech
        }

        // whisper.cpp's single-pass decoder degenerates on long-form audio (skips
        // segments, falls into hallucination loops past ~90s). Split anything
        // longer into 30s chunks via ffmpeg and transcribe independently.
        let duration = audioDurationSeconds(audioFile)
        if canceller?.isCancelled == true { return .cancelled }
        if duration >= longFormThresholdSeconds,
           FileManager.default.isExecutableFile(atPath: Paths.ffmpeg) {
            note("long-form path, duration=\(String(format: "%.1f", duration))s, chunking")
            let chunked = chunkedTranscribe(audioFile: audioFile, modelPath: modelPath, language: language, canceller: canceller)
            if shouldFallbackFromChunkedResult(chunked) {
                note("chunked path failed, falling back to single-pass")
            } else {
                return chunked
            }
        } else {
            note("short-form path, duration=\(String(format: "%.1f", duration))s")
        }

        // Both the native CLI and the macOS wrapper can emit long repeat
        // loops. Only short-form audio with room for independent chunks is
        // eligible. Keep the normal first pass and long-form fallback intact.
        if duration > Double(chunkSeconds), duration < longFormThresholdSeconds,
           FileManager.default.isExecutableFile(atPath: Paths.ffmpeg) {
            return runWhisperCli(audioFile: audioFile, modelPath: modelPath, language: language,
                                 canceller: canceller, retryBudget: retryBudget, retryChunks: { retry in
                decodeWhisperChunks(audioFile: audioFile, modelPath: modelPath, language: language,
                                    canceller: canceller, retry: retry)
            })
        }
        return runWhisperCli(audioFile: audioFile, modelPath: modelPath, language: language,
                             canceller: canceller, segmentTiming: duration <= Double(chunkSeconds))
    }

    /// Pure: one `transcribe:` diagnostics line, naming its job when known.
    static func transcribeDiagnostic(_ message: String, jobTag: String?) -> String {
        "transcribe: \(message)" + (jobTag.map { "; job \($0)" } ?? "")
    }

    private static let longFormThresholdSeconds: TimeInterval = 90
    private static let chunkSeconds = 30
    /// Pause-aligned chunking: a chunk ends at the longest pause found between
    /// `minChunkSeconds` and `chunkSeconds` after its start. A blind 30 s cut
    /// slices a phrase in half, and whisper then drops the trailing words of
    /// the earlier chunk (STT tail drop, 2026-09-25). Falls back to a hard
    /// 30 s cut only when that window contains no pause at all.
    static let minChunkSeconds: TimeInterval = 15
    static let silenceNoiseDB = "-35dB"
    static let minPauseSeconds = "0.3"

    /// Pure: parse ffmpeg `silencedetect` output into (start, end) pauses.
    static func parsedSilences(_ output: String) -> [(start: Double, end: Double)] {
        func values(_ key: String) -> [Double] {
            guard let expression = try? NSRegularExpression(pattern: key + #":\s*(-?[0-9.]+)"#) else { return [] }
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            return expression.matches(in: output, range: range).compactMap { match in
                Range(match.range(at: 1), in: output).flatMap { Double(output[$0]) }
            }
        }
        return Array(zip(values("silence_start"), values("silence_end"))).map { (start: $0.0, end: $0.1) }
    }

    /// Pure: choose chunk boundaries (seconds) for `duration`, cutting in the
    /// middle of the longest pause inside each [start+min, start+max] window.
    static func pauseAlignedCutPoints(duration: Double, silences: [(start: Double, end: Double)],
                                      minChunk: Double = minChunkSeconds,
                                      maxChunk: Double = Double(chunkSeconds)) -> [Double] {
        var cuts: [Double] = []
        var start = 0.0
        while duration - start > maxChunk {
            let window = silences
                .map { (length: $0.end - $0.start, middle: ($0.start + $0.end) / 2) }
                .filter { $0.middle >= start + minChunk && $0.middle <= start + maxChunk }
            let cut = window.max(by: { $0.length < $1.length })?.middle ?? start + maxChunk
            cuts.append(cut)
            start = cut
        }
        return cuts
    }

    private static func detectSilences(_ audioFile: String,
                                       canceller: TranscriptionCanceller?,
                                       retry: WhisperRetry?) -> [(start: Double, end: Double)] {
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: Paths.ffmpeg)
        proc.arguments = ["-hide_banner", "-nostdin", "-i", audioFile,
                          "-af", "silencedetect=noise=\(silenceNoiseDB):d=\(minPauseSeconds)",
                          "-f", "null", "-"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = pipe
        if let canceller, !canceller.register(proc) { return [] }
        do { try runBounded(proc, retry: retry) } catch { canceller?.clear(); return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        retry?.clear()
        canceller?.clear()
        guard proc.terminationStatus == 0 else { return [] }
        return parsedSilences(String(data: data, encoding: .utf8) ?? "")
    }
    private static let silenceDBFSThreshold = -70.0

    static func parsedMeanVolumeDBFS(_ output: String) -> Double? {
        let pattern = #"mean_volume:\s*(-?(?:inf|\d+(?:\.\d+)?))\s*dB"#
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(output.startIndex..<output.endIndex, in: output)
        guard let match = expression.matches(in: output, range: range).last,
              let valueRange = Range(match.range(at: 1), in: output)
        else { return nil }
        let raw = String(output[valueRange]).lowercased()
        if raw == "-inf" { return -.infinity }
        return Double(raw)
    }

    static func shouldSkipSilentInput(meanVolumeDBFS: Double?) -> Bool {
        guard let meanVolumeDBFS else { return false }
        return meanVolumeDBFS <= silenceDBFSThreshold
    }

    private static func isEffectivelySilent(_ audioFile: String) -> Bool? {
        guard FileManager.default.isExecutableFile(atPath: Paths.ffmpeg) else { return nil }
        let process = Process()
        let diagnostics = Pipe()
        process.executableURL = URL(fileURLWithPath: Paths.ffmpeg)
        process.arguments = ["-hide_banner", "-nostdin", "-i", audioFile,
                             "-af", "volumedetect", "-f", "null", "-"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = diagnostics
        process.environment = subprocessEnv
        do { try runBounded(process) } catch { return nil }
        let data = diagnostics.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let output = String(data: data, encoding: .utf8) ?? ""
        return shouldSkipSilentInput(meanVolumeDBFS: parsedMeanVolumeDBFS(output))
    }

    /// Shared by short and chunked transcription; auto is passed unchanged.
    static func whisperArguments(audioFile: String, modelPath: String, language: String) -> [String] {
        ["-m", modelPath, "-f", audioFile, "--no-timestamps", "-l", language]
    }

    /// No native decoder is a launch target here. A bundled build already has
    /// the wrapper next to its engine; every other build supplies the engine
    /// path to that same wrapper (including an explicit custom CLI).
    static func whisperDecoderInvocation(wrapper: String, cli: String, arguments: [String])
        -> (wrapper: URL, arguments: [String]) {
        let wrapperURL = URL(fileURLWithPath: wrapper)
        let cliURL = URL(fileURLWithPath: cli)
        let prefix = wrapperURL.path == cliURL.path ? [] : ["--voicehub-decoder", cliURL.path]
        return (wrapperURL, prefix + arguments)
    }

    private static func runWhisperCli(audioFile: String, modelPath: String, language: String,
                                      canceller: TranscriptionCanceller? = nil,
                                      segmentTiming: Bool = false,
                                      retryBudget: WhisperRetryBudget? = nil,
                                      retry: WhisperRetry? = nil,
                                      retryChunks: ((WhisperRetry) -> [TranscriptionResult])? = nil) -> TranscriptionResult {
        let arguments = whisperArguments(audioFile: audioFile, modelPath: modelPath, language: language)
        let options = retry != nil ? ["--voicehub-retry-chunk"] : (segmentTiming ? ["--voicehub-segment-timing"] : [])
        let invocation = whisperDecoderInvocation(wrapper: Paths.whisperWrapper, cli: Paths.whisperCli,
                                                  arguments: options + arguments)
        var environment = subprocessEnv
        environment["VOICEHUB_FFMPEG"] = URL(fileURLWithPath: Paths.ffmpeg).path
        return runWhisperCommand(
            executableURL: invocation.wrapper, arguments: invocation.arguments, environment: environment,
            canceller: canceller, retryBudget: retryBudget, retry: retry, retryChunks: retryChunks
        )
    }

    /// `environment` defaults to `subprocessEnv` so the whisper wrapper sees
    /// VOICEHUB_HOME inside the packaged app. Without it the wrapper treats the
    /// bundle as a source install and enables its tuned Silero VAD path, which
    /// on the embedded runtime drops speech after a pause and invents an early
    /// ending (the 1.4.2 "STT tail drop"). Do not launch whisper without it.
    static func runWhisperCommand(executableURL: URL, arguments: [String],
                                  environment: [String: String] = subprocessEnv,
                                  canceller: TranscriptionCanceller? = nil,
                                  retryBudget: WhisperRetryBudget? = nil,
                                  retry: WhisperRetry? = nil,
                                  retryChunks: ((WhisperRetry) -> [TranscriptionResult])? = nil) -> TranscriptionResult {
        let started = ProcessInfo.processInfo.systemUptime
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = executableURL
        proc.arguments = arguments
        proc.environment = environment
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        // Register before launch so a cancel arriving mid-flight can terminate
        // the live process. If cancel already fired, skip launching entirely.
        if let canceller, !canceller.register(proc) { return .cancelled }
        do {
            try runBounded(proc, timeout: 300, retry: retry)
        } catch is WhisperRetry.Stopped {
            canceller?.clear()
            return .failed(exitStatus: nil)
        } catch {
            canceller?.clear()
            appendDiagnostic("whisper: launch failed: \(error.localizedDescription)")
            return .failed(exitStatus: nil)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        retry?.clear()
        canceller?.clear()
        if canceller?.isCancelled == true { return .cancelled }
        if retry?.isPreempted == true { return .failed(exitStatus: nil) }

        let raw = (String(data: data, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Exec-mode retry chunks return untimed native text. Match the normal
        // wrapper's sentence whitespace normalization before comparing it.
        let output = retry == nil ? raw : raw.replacingOccurrences(
            of: #"(?<=[.!?])\s+"#, with: " ", options: .regularExpression)
        guard proc.terminationStatus == 0 else {
            appendDiagnostic("whisper: decoder failed status=\(proc.terminationStatus)")
            return .failed(exitStatus: proc.terminationStatus)
        }
        guard !output.isEmpty else { return .noSpeech }
        let original = TranscriptionResult.transcript(output)
        // This is a trigger for a different audio decode, not a text filter.
        guard let retryChunks, output.utf8.count <= 8_192 else { return original }
        let words = output.split(whereSeparator: \.isWhitespace)
        let loops = whisperLoopUnits(in: words)
        guard !loops.isEmpty else { return original }
        let firstPassSeconds = ProcessInfo.processInfo.systemUptime - started
        if let retryBudget, !retryBudget.permitsRetry(firstPassSeconds: firstPassSeconds) {
            appendDiagnostic("whisper: skipped repeat retry (deadline or queued work)")
            return original
        }

        let cutoff = retryBudget?.cutoff ?? .infinity
        let decode: (WhisperRetry) -> [TranscriptionResult] = { retry in
            appendDiagnostic("whisper: retrying repeated output with pause-aligned chunks")
            return retryChunks(retry)
        }
        let chunks: [TranscriptionResult]?
        if let slot = retryBudget?.slot {
            chunks = slot.tryRetry(cutoff: cutoff, decode)
        } else {
            chunks = decode(WhisperRetry(cutoff: cutoff))
        }
        if canceller?.isCancelled == true { return .cancelled }
        guard let chunks else {
            appendDiagnostic("whisper: yielded repeat retry to another request")
            return original
        }
        if chunks.contains(.cancelled) { return .cancelled }
        let pieces = chunks.compactMap { result -> String? in
            if case .transcript(let text) = result { return text }
            return nil
        }
        guard pieces.count >= 2, pieces.count == chunks.count,
              pieces.allSatisfy({ $0.utf8.count <= 8_192 }) else { return original }
        let chunkWords = pieces.map { $0.split(whereSeparator: \.isWhitespace) }
        guard chunkRetryCorroborates(primary: words, chunks: chunkWords, loopUnits: loops) else { return original }
        appendDiagnostic("whisper: accepted pause-aligned chunk retry")
        return .transcript(pieces.joined(separator: " "))
    }

    private static func chunkRetryCorroborates(primary: [Substring], chunks: [[Substring]],
                                              loopUnits: Set<[Substring]>) -> Bool {
        let candidate = chunks.flatMap { $0 }
        guard whisperLoopUnits(in: candidate).isEmpty else { return false }
        var offset = 0
        let spans = chunks.map { chunk in
            defer { offset += chunk.count }
            return offset..<(offset + chunk.count)
        }
        for unit in loopUnits {
            let starts = primary.indices.filter { primary[$0...].starts(with: unit) }
            guard let first = starts.first, let last = starts.last else { continue }
            let end = last + unit.count
            var gaps: [[Substring]] = []
            for (left, right) in zip(starts, starts.dropFirst()) {
                let after = left + unit.count
                guard after <= right else { break }
                gaps.append(Array(primary[after..<right]))
            }
            guard gaps.count + 1 == starts.count else { continue }
            let context = gaps.first(where: { !$0.isEmpty }) ?? []
            // Some looping windows output B twice and omit the preceding A
            // on the second B (A B B / A B B). Restore A only when it is the
            // same short contextual prefix already in the primary and each
            // complete A B is heard in a different, independent audio chunk.
            guard context.count <= 12, first >= context.count,
                  gaps.allSatisfy({ $0.isEmpty || $0 == context }) else { continue }
            let start = first - context.count
            guard primary[start..<first].elementsEqual(context),
                  candidate.starts(with: primary[..<start]) else { continue }
            let spokenUnit = context + unit
            var cursor = start
            var copies = 0
            var usedChunks = Set<Int>()
            while candidate[cursor...].starts(with: spokenUnit) {
                if !context.isEmpty {
                    guard let index = spans.firstIndex(where: { $0.contains(cursor)
                        && $0.upperBound >= cursor + spokenUnit.count }), usedChunks.insert(index).inserted else { break }
                }
                copies += 1
                cursor += spokenUnit.count
            }
            guard copies > 0, copies < starts.count, context.isEmpty || copies >= 2 else { continue }
            // A retry must preserve the known continuation verbatim. If the
            // primary ended in the loop, only an independent last chunk with
            // new words can supply the missing ending.
            if end < primary.count, candidate[cursor...].elementsEqual(primary[end...]) { return true }
            if end == primary.count, cursor == spans.last?.lowerBound, let tail = chunks.last,
               tail.count >= 4, !tail.indices.contains(where: { tail[$0...].starts(with: unit) }) {
                let known = Set(primary)
                if tail.contains(where: { !known.contains($0) }) { return true }
            }
        }
        return false
    }

    private static func whisperLoopUnits(in words: [Substring]) -> Set<[Substring]> {
        // Require five exact copies of a long unit, or the same long tandem
        // duplication in two separate places (for example A B B / A B B / A B).
        // A genuine read-back twice or three times is not enough to trigger.
        let minimumPeriod = 13
        guard words.count >= minimumPeriod * 4 else { return [] }
        var firstPairs: [[Substring]: Int] = [:]
        var strong = Set<[Substring]>()
        for start in 0...(words.count - minimumPeriod * 2) {
            let maximumPeriod = min(64, (words.count - start) / 2)
            for period in 1...maximumPeriod where words[start] == words[start + period] {
                let unit = words[start..<(start + period)]
                let duplicate = start + period
                guard unit.elementsEqual(words[duplicate..<(duplicate + period)]) else { continue }
                // Look for the shortest tandem period first; do not inflate a
                // repeated word or four-word refrain into a long period.
                guard period >= minimumPeriod else { break }
                let key = Array(unit)
                if let first = firstPairs[key], first + 2 * period < duplicate {
                    strong.insert(key)
                } else if start + 5 * period <= words.count,
                          (2..<5).allSatisfy({ copy in
                              let offset = start + copy * period
                              return unit.elementsEqual(words[offset..<(offset + period)])
                          }) {
                    strong.insert(key)
                }
                if firstPairs[key] == nil { firstPairs[key] = duplicate }
                break
            }
        }
        return strong
    }

    static func aggregateChunkTranscriptions(_ results: [TranscriptionResult]) -> TranscriptionResult {
        var pieces: [String] = []
        for result in results {
            switch result {
            case .transcript(let piece):
                pieces.append(piece)
            case .noSpeech:
                continue
            case .failed, .cancelled:
                return result
            }
        }
        return pieces.isEmpty ? .noSpeech : .transcript(pieces.joined(separator: " "))
    }

    static func shouldFallbackFromChunkedResult(_ result: TranscriptionResult) -> Bool {
        if case .failed = result { return true }
        return false
    }

    static func sttJobOutcome(for result: TranscriptionResult) -> JobOutcome {
        switch result {
        case .transcript(let text):
            return JobOutcome(text: text)
        case .noSpeech:
            return JobOutcome(text: "")
        case .failed(let exitStatus):
            let detail = exitStatus.map { " (status \($0))" } ?? ""
            return JobOutcome(error: "transcription failed\(detail)")
        case .cancelled:
            return JobOutcome(error: "transcription cancelled")
        }
    }

    static func desktopTranscriptionDisposition(
        for result: TranscriptionResult
    ) -> DesktopTranscriptionDisposition {
        switch result {
        case .transcript(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? .finishSilently : .deliver(trimmed)
        case .noSpeech:
            return .finishSilently
        case .failed(let exitStatus):
            return .failed(exitStatus: exitStatus)
        case .cancelled:
            return .cancelled
        }
    }

    private static func chunkedTranscribe(audioFile: String, modelPath: String, language: String,
                                          canceller: TranscriptionCanceller? = nil) -> TranscriptionResult {
        aggregateChunkTranscriptions(decodeWhisperChunks(audioFile: audioFile, modelPath: modelPath,
                                                         language: language, canceller: canceller))
    }

    private static func decodeWhisperChunks(audioFile: String, modelPath: String, language: String,
                                           canceller: TranscriptionCanceller?,
                                           retry: WhisperRetry? = nil) -> [TranscriptionResult] {
        let requirePauseCuts = retry != nil
        let tempDir = NSTemporaryDirectory().appending("voicehub-chunks-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tempDir) }

        let pattern = "\(tempDir)/chunk_%03d.wav"
        let duration = audioDurationSeconds(audioFile, retry: retry)
        guard duration.isFinite, duration <= maximumAudioSeconds else { return [.failed(exitStatus: nil)] }
        let silences = detectSilences(audioFile, canceller: canceller, retry: retry)
        // The real Linux replay still looped in a 29-second retry chunk.
        // Keep retry chunks shorter; do not change normal long-form routing.
        let maximumChunk = requirePauseCuts ? 24 : chunkSeconds
        let cuts = pauseAlignedCutPoints(duration: duration, silences: silences,
                                         minChunk: requirePauseCuts ? 10 : minChunkSeconds,
                                         maxChunk: Double(maximumChunk))
        if canceller?.isCancelled == true { return [.cancelled] }
        // A retry is speculative; never risk splitting a word at a hard cut.
        if requirePauseCuts && (cuts.isEmpty || !cuts.allSatisfy({ cut in
            silences.contains { ($0.start + $0.end) / 2 == cut }
        })) { return [] }
        let segmentArguments: [String] = cuts.isEmpty
            ? ["-segment_time", String(chunkSeconds)]
            : ["-segment_times", cuts.map { String(format: "%.3f", $0) }.joined(separator: ",")]
        let split = Process()
        split.executableURL = URL(fileURLWithPath: Paths.ffmpeg)
        split.arguments = ["-y", "-i", audioFile, "-f", "segment"] + segmentArguments + ["-c", "copy", pattern]
        split.standardOutput = FileHandle.nullDevice
        split.standardError = FileHandle.nullDevice
        if let canceller, !canceller.register(split) { return [.cancelled] }
        do {
            try runBounded(split, retry: retry)
        } catch is WhisperRetry.Stopped {
            canceller?.clear()
            return []
        } catch {
            canceller?.clear()
            appendDiagnostic("chunkedTranscribe: ffmpeg launch failed: \(error.localizedDescription)")
            return [.failed(exitStatus: nil)]
        }
        split.waitUntilExit()
        retry?.clear()
        canceller?.clear()
        if canceller?.isCancelled == true { return [.cancelled] }
        if retry?.isPreempted == true { return [] }
        guard split.terminationStatus == 0 else {
            appendDiagnostic("chunkedTranscribe: ffmpeg split failed status=\(split.terminationStatus)")
            return [.failed(exitStatus: split.terminationStatus)]
        }

        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: tempDir) else {
            return [.failed(exitStatus: nil)]
        }
        let chunks = entries
            .filter { $0.hasPrefix("chunk_") && $0.hasSuffix(".wav") }
            .sorted()
            .map { "\(tempDir)/\($0)" }
        if chunks.isEmpty {
            appendDiagnostic("chunkedTranscribe: ffmpeg produced no chunks")
            return [.failed(exitStatus: nil)]
        }
        appendDiagnostic("chunkedTranscribe: \(chunks.count) pause-aligned chunks (max \(maximumChunk)s)")

        var results: [TranscriptionResult] = []
        for chunk in chunks {
            if canceller?.isCancelled == true { return [.cancelled] }
            let result = runWhisperCli(
                audioFile: chunk, modelPath: modelPath,
                language: language, canceller: canceller, retry: retry
            )
            results.append(result)
            if case .failed = result { break }
            if case .cancelled = result { break }
        }
        return results
    }

    private static func audioDurationSeconds(_ audioFile: String, retry: WhisperRetry? = nil) -> TimeInterval {
        guard FileManager.default.isExecutableFile(atPath: Paths.ffprobe) else { return .infinity }
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: Paths.ffprobe)
        proc.arguments = ["-v", "error",
                          "-show_entries", "format=duration",
                          "-of", "default=noprint_wrappers=1:nokey=1",
                          audioFile]
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try runBounded(proc, timeout: 30, retry: retry) } catch { return .infinity }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        retry?.clear()
        guard proc.terminationStatus == 0 else { return .infinity }
        let raw = (String(data: data, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let duration = TimeInterval(raw), duration.isFinite, duration >= 0 else { return .infinity }
        return duration
    }
}
