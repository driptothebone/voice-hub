import Foundation

/// A UTF-16 range, as Accessibility reports `AXSelectedTextRange` (a CFRange).
struct AXTextRange: Equatable {
    var location: Int
    var length: Int
}

/// What Accessibility could read about the focused text element, before or
/// after an `AXSelectedText` write. Held in memory only for the comparison;
/// never logged (it is document content).
struct AXTextSnapshot: Equatable {
    /// `AXValue`, when the element exposes its text as a string.
    var value: String?
    /// `AXSelectedTextRange` (the caret is a zero-length range).
    var selection: AXTextRange?
    /// `AXNumberOfCharacters` (UTF-16 units).
    var characterCount: Int?

    static let unreadable = AXTextSnapshot(value: nil, selection: nil, characterCount: nil)

    /// Readable enough that a second read can PROVE whether a write landed:
    /// either the full text, or its length plus where the caret is.
    var canProveChange: Bool {
        value != nil || (characterCount != nil && selection != nil)
    }
}

/// What a read-back after an AX write shows.
enum AXWriteCheck: String, Equatable {
    /// The text is there: the expected result, or a new occurrence of it.
    case verified
    /// Nothing changed. The app accepted the call and ignored it (VS Code).
    case unchanged
    /// Something changed, or could not be re-read, and it does not show the
    /// text. Not proof of an insert.
    case unverifiable
}

/// The outcome of the Accessibility step of delivery. Only `.verified` counts
/// as inserted; every other case falls through to the clipboard paste.
enum AXInsertResult: Equatable {
    /// Electron app (VS Code, Cursor, …): its editor can take the AX write into
    /// a hidden field without the editor ever seeing it, so read-back can't be
    /// trusted there. The write is never attempted.
    case skippedElectron
    /// No focused element could be read.
    case noFocusedElement
    /// The focused element can't be read back, so a write could never be
    /// proven. Never write blind: a blind write that silently works would make
    /// the paste fallback type the text twice.
    case skippedUnreadable
    /// `AXSelectedText` is not settable on the focused element.
    case notSettable
    /// The app returned an error for the write.
    case writeRefused
    case verified
    case unchanged
    case unverifiable

    /// Whether the transcript may be reported as inserted (no paste needed).
    var inserted: Bool { self == .verified }

    /// An AX write was sent and not proven. The wait (settle window, or a slow
    /// refusal) lets the foreground, window or focus move, so the paste that
    /// follows needs a fresh `DeliveryGuard` decision. The skips happened
    /// without any wait.
    var needsFreshGuardBeforePaste: Bool {
        switch self {
        case .writeRefused, .unchanged, .unverifiable: return true
        case .skippedElectron, .noFocusedElement, .skippedUnreadable, .notSettable, .verified: return false
        }
    }

    /// Diagnostics wording. Says "attempted" for every write that was not
    /// proven, so the log can no longer claim an insert nobody saw. Contains no
    /// transcript or document text.
    var logLabel: String {
        switch self {
        case .skippedElectron: return "skipped (Electron app, write not attempted)"
        case .noFocusedElement: return "skipped (no focused element)"
        case .skippedUnreadable: return "skipped (focused text can't be read back)"
        case .notSettable: return "skipped (selected text not settable)"
        case .writeRefused: return "attempted, refused by app"
        case .verified: return "verified"
        case .unchanged: return "attempted, text unchanged"
        case .unverifiable: return "attempted, not proven"
        }
    }
}

/// The focused text element, as the AX step needs it. `Services` wraps an
/// `AXUIElement`; tests use a fake.
protocol AXTextElement {
    func snapshot() -> AXTextSnapshot
    func isSelectedTextSettable() -> Bool
    /// Returns true when the AX call itself reported success. That is NOT proof
    /// the text landed.
    func setSelectedText(_ text: String) -> Bool
}

/// The paste methods of the clipboard fallback, in the order they are tried.
enum PasteMethod: String, Equatable {
    case systemEventsKeystroke
    case systemEventsMenu
    case coreGraphics

    /// Diagnostics wording. A paste is a keystroke into the target; nothing
    /// confirms it arrived, so it is logged as attempted.
    var attemptedStatus: String {
        switch self {
        case .systemEventsKeystroke: return "Paste attempted via System Events (unverified)"
        case .systemEventsMenu: return "Paste attempted via System Events menu (unverified)"
        case .coreGraphics: return "Paste attempted via CoreGraphics (unverified)"
        }
    }
}

/// Pure "did the AX insert really happen, or do we paste?" policy (#78).
///
/// Cause: VS Code accepts an `AXSelectedText` write with `.success` and drops
/// it. The old ladder counted that call as "inserted" and never reached the
/// paste, so the transcript reached Recents and nowhere else.
enum AXInsertPolicy {

    /// Electron editors, matched by bundle id when the bundle can't be read.
    /// Any other Electron app is caught by `isElectronApp(bundleURL:)`.
    static let electronBundleIDs: Set<String> = [
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.vscodium",
        "com.todesktop.230313mzl4w4u92", // Cursor
    ]

    /// Every Electron app ships this framework inside its bundle.
    static let electronFrameworkPath = "Contents/Frameworks/Electron Framework.framework"

    static func isElectronApp(bundleID: String?, bundleURL: URL?,
                              fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Bool {
        if let bundleID, electronBundleIDs.contains(bundleID) { return true }
        guard let bundleURL else { return false }
        return fileExists(bundleURL.appendingPathComponent(electronFrameworkPath).path)
    }

    /// Electron: CoreGraphics Cmd+V first (#78: the System Events keystroke
    /// once left nothing in VS Code). Everything else keeps the old order.
    static func pasteOrder(isElectron: Bool) -> [PasteMethod] {
        isElectron
            ? [.coreGraphics, .systemEventsKeystroke, .systemEventsMenu]
            : [.systemEventsKeystroke, .systemEventsMenu, .coreGraphics]
    }

    /// Read-back delays after the write (seconds, cumulative ~0.5 s). Some apps
    /// apply the write a beat later; a verified read stops the wait early.
    static let defaultSettle: [TimeInterval] = [0.05, 0.1, 0.15, 0.2]

    /// The AX step: decide whether to write, write, then prove it.
    static func attempt(_ text: String,
                        isElectron: Bool,
                        element: () -> AXTextElement?,
                        settle: [TimeInterval] = defaultSettle,
                        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> AXInsertResult {
        if isElectron { return .skippedElectron }
        guard let element = element() else { return .noFocusedElement }
        let before = element.snapshot()
        guard before.canProveChange else { return .skippedUnreadable }
        guard element.isSelectedTextSettable() else { return .notSettable }
        guard element.setSelectedText(text) else { return .writeRefused }

        var last = AXWriteCheck.unverifiable
        for delay in settle.isEmpty ? [0] : settle {
            sleep(delay)
            last = check(text: text, before: before, after: element.snapshot())
            if last == .verified { return .verified }
        }
        return last == .unchanged ? .unchanged : .unverifiable
    }

    /// Compare the read-back with what the write should have produced.
    static func check(text: String, before: AXTextSnapshot, after: AXTextSnapshot) -> AXWriteCheck {
        let insertedLength = (text as NSString).length

        if let was = before.value, let now = after.value {
            if let range = before.selection,
               let expected = splice(was, range: range, with: text), expected != was, now == expected {
                return .verified
            }
            // Apps may adjust whitespace around the insert. A NEW occurrence of
            // the trimmed text is still proof; text that was already in the
            // document is not.
            let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !needle.isEmpty, occurrences(of: needle, in: now) > occurrences(of: needle, in: was) {
                return .verified
            }
            if now == was {
                // Same text. The only way that proves a write is replacing a
                // selection that already held exactly the requested text: the
                // splice must reproduce the unchanged value, and the caret must
                // have moved to the end of the insert. Caret movement alone
                // proves nothing (the text may never have been written).
                if let range = before.selection, let caret = after.selection,
                   splice(was, range: range, with: text) == was,
                   caret == AXTextRange(location: range.location + insertedLength, length: 0),
                   caret != range {
                    return .verified
                }
                return .unchanged
            }
            return .unverifiable
        }

        if let wasCount = before.characterCount, let range = before.selection,
           let nowCount = after.characterCount, let caret = after.selection {
            let expectedCount = wasCount - range.length + insertedLength
            let expectedCaret = AXTextRange(location: range.location + insertedLength, length: 0)
            if nowCount == expectedCount, caret == expectedCaret, expectedCaret != range || nowCount != wasCount {
                return .verified
            }
            if nowCount == wasCount, caret == range { return .unchanged }
            return .unverifiable
        }

        return .unverifiable
    }

    /// `value` with the UTF-16 `range` replaced by `text`; nil if the range is
    /// outside the value (the selection and value were read inconsistently).
    static func splice(_ value: String, range: AXTextRange, with text: String) -> String? {
        let ns = value as NSString
        guard range.location >= 0, range.length >= 0, range.location + range.length <= ns.length else { return nil }
        return ns.replacingCharacters(in: NSRange(location: range.location, length: range.length), with: text)
    }

    private static func occurrences(of needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }
}

/// What the last two rungs of delivery ended in.
enum FinalDeliveryOutcome: Equatable {
    case insertedViaAX
    /// The fresh guard check after the AX attempt found positive evidence the
    /// paste would go to the wrong place. Nothing was copied or pasted.
    case held(DeliveryHoldReason)
    case pasted(PasteMethod)
    case copiedOnly
}

/// The side effects of the AX-then-paste steps, injectable so the order of
/// decisions is testable without AppKit.
struct FinalDeliverySteps {
    /// Run the AX step (decide, write, read back).
    var axInsert: () -> AXInsertResult
    /// Observe the target RIGHT NOW: the actual frontmost PID (never assumed),
    /// window verdict, fingerprint and text focus. Must not raise or activate.
    var observeNow: () -> ObservedTarget
    /// Put the transcript on the clipboard.
    var copy: () -> Void
    /// Try one paste method; true when the keystroke was posted.
    var paste: (PasteMethod) -> Bool
    /// Diagnostics sink. Never receives transcript or document text.
    var log: (String) -> Void = { _ in }
}

enum FinalDelivery {
    /// AX insert (counts only when proven) → fresh guard → clipboard paste.
    ///
    /// The first `DeliveryGuard` decision happens before the AX step. An
    /// unproven AX write can take most of a second (settle window), during
    /// which the user can switch apps, windows or tabs; a paste posted after
    /// that follows the NEW foreground. So when an AX write was sent and not
    /// proven, the guard runs again on freshly observed evidence before the
    /// clipboard is touched or any key is posted. `verify` keeps its meaning:
    /// off, only a missing target app holds. Unknown evidence never holds.
    static func run(isElectron: Bool,
                    targetPID: pid_t?,
                    captured: TargetFingerprint,
                    verify: Bool,
                    axTrusted: Bool,
                    steps: FinalDeliverySteps) -> FinalDeliveryOutcome {
        var recheck = false
        if axTrusted {
            let result = steps.axInsert()
            if result.inserted { return .insertedViaAX }
            recheck = result.needsFreshGuardBeforePaste
        }

        if recheck {
            let fresh = steps.observeNow()
            if case .hold(let reason) = DeliveryGuard.decide(targetPID: targetPID, captured: captured,
                                                             observed: fresh, verify: verify) {
                steps.log("paste held after AX attempt (\(reason.rawValue)) "
                          + "pid=\(targetPID.map(String.init) ?? "-") "
                          + "front=\(fresh.frontmostPID.map(String.init) ?? "-") "
                          + "window=\(fresh.window.rawValue) focus=\(fresh.focus.rawValue) "
                          + "region=\(fresh.fingerprint.region.rawValue)/was=\(captured.region.rawValue) "
                          + "documentChanged=\(fresh.fingerprint.document != captured.document)")
                return .held(reason)
            }
        }

        steps.copy()
        for method in AXInsertPolicy.pasteOrder(isElectron: isElectron) where steps.paste(method) {
            return .pasted(method)
        }
        return .copiedOnly
    }
}
