import Foundation

/// Explicit lifecycle for a dictation job. Capture is decoupled from
/// transcription: stopping a recording enqueues a job and frees the mic/UI
/// immediately.
///
///   queued       -> recording persisted, waiting for the bounded worker
///   transcribing -> the single serial worker is running whisper on it
///   ready        -> transcript produced, about to be delivered
///   delivered    -> inserted into the original target (or copied as fallback)
///   failed       -> transcription/normalize failed or produced no text
///   cancelled    -> user discarded it before delivery
enum DictationJobState: String {
    case queued
    case transcribing
    case ready
    case delivered
    case failed
    case cancelled

    /// A job that still occupies the transcription pipeline (drives the
    /// menu-bar "transcribing" icon and the popover queue badge).
    var isActive: Bool { self == .queued || self == .transcribing }
    /// A job that has reached a terminal state.
    var isTerminal: Bool { self == .delivered || self == .failed || self == .cancelled }
}
