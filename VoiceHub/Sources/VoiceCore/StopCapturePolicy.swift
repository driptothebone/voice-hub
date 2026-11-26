import Foundation

/// Pure policy for the S52 "stop wins" dictation retarget.
///
/// The target used to be captured ONLY at recording start. That mismatched how
/// dictation is actually used: the hotkey press that ENDS the recording is the
/// user's freshest statement of where the text should go (they aim, then stop).
/// So the target is now re-captured at stop and the stop capture wins whenever
/// it resolved one; the start capture remains the fallback so a stop that can't
/// resolve a target (no external app since launch, target quit mid-recording)
/// never downgrades a good capture to nothing.
enum StopCapturePolicy {
    enum Choice: Equatable { case stop, start }

    /// Which capture supplies the delivery target.
    static func choose(startPID: pid_t?, stopPID: pid_t?) -> Choice {
        stopPID != nil ? .stop : .start
    }

    /// Did the target meaningfully change between start and stop? Drives the
    /// "retargeted" diagnostic and the re-flash of the (new) target window —
    /// purely informational, never a delivery decision.
    ///
    /// `windowsEqual` is the caller's CFEqual of the two captured windows, nil
    /// when either side has no window to compare (then only the app identity
    /// can be judged, and an unreadable window is NOT reported as a change).
    static func changed(startPID: pid_t?, stopPID: pid_t?, windowsEqual: Bool?) -> Bool {
        guard let stopPID else { return false }        // stop unresolved → start kept
        guard let startPID else { return true }        // had nothing, now targeted
        if startPID != stopPID { return true }
        if let windowsEqual { return !windowsEqual }
        return false
    }
}
