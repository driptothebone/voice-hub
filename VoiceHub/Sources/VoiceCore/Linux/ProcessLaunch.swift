#if os(Linux)
import Foundation
import Glibc

/// Linux: Foundation's `Process.run()` hands the calling thread's signal mask
/// to the child. Dispatch worker threads, where Voice Hub launches its
/// engines, block nearly every signal, so the helper supervisor, whisper-cli
/// and FFmpeg would start with SIGTERM blocked: `terminate()` (cancel, the
/// transcription deadline) would never reach them. Launch with an empty mask
/// for the duration of the spawn, then restore the thread's own mask.
/// macOS launches are unchanged and do not use this.
enum ProcessLaunch {
    static func run(_ process: Process) throws {
        var empty = sigset_t()
        var previous = sigset_t()
        sigemptyset(&empty)
        pthread_sigmask(SIG_SETMASK, &empty, &previous)
        defer { pthread_sigmask(SIG_SETMASK, &previous, nil) }
        try process.run()
    }
}
#endif
