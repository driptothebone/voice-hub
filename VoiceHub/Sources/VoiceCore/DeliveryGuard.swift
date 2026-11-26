import Foundation

/// Why a ready transcript was NOT auto-inserted. Kept as a plain enum (rather
/// than a pre-built string) so the decision logic stays pure and testable, and
/// the user-facing wording is localized at the edge in `VoiceAppState`.
enum DeliveryHoldReason: String, Equatable {
    /// The captured PID is gone, or has been recycled onto a different app.
    case appGone
    /// The target app refused to come to the front (macOS denied the activation,
    /// or another app grabbed focus first). Pasting now would land somewhere else.
    case notFrontmost
    /// The right app is frontmost, but a DIFFERENT window of it has focus than the
    /// one dictated into, and it refused to be raised. Two windows of one app
    /// share a PID, so an app-level paste would silently land in the wrong one.
    case wrongWindow
    /// The window the user dictated INTO is no longer showing the same document —
    /// they navigated, or switched tab. The classic browser case.
    case documentChanged
    /// The app is frontmost and correct, but nothing that accepts text is focused,
    /// so a Cmd+V would be swallowed by the page (or worse, hit a shortcut).
    case noTextFocus
    /// Focus moved between REGIONS of the app — most importantly between a web
    /// page and the browser's own address bar. Both accept text, so the text-focus
    /// check can't catch it; without this a transcript dictated into a page lands
    /// in the URL bar. Measured in Safari, which reports its address bar as a
    /// perfectly valid `AXTextField` under an `AXToolbar`.
    case focusMovedRegion

    /// Localized, user-facing explanation. `%@` is the target app's display name.
    func localized(target: String) -> String {
        switch self {
        case .appGone:
            return L("the original app is no longer available")
        case .notFrontmost:
            return L("%@ wouldn’t come to the front", target)
        case .wrongWindow:
            return L("a different %@ window is in front", target)
        case .documentChanged:
            return L("the page in %@ changed while you were dictating", target)
        case .noTextFocus:
            return L("no text field is focused in %@", target)
        case .focusMovedRegion:
            return L("focus moved elsewhere in %@", target)
        }
    }
}

/// What the AX probe could tell us about the element that currently has keyboard
/// focus in the target app — i.e. where a Cmd+V would actually go.
///
/// `unknown` is deliberately distinct from `refusesText`: plenty of apps expose
/// no usable Accessibility tree at all (or deny us), and those have always been
/// delivered to successfully via the clipboard. Treating "we couldn't tell" as a
/// refusal would regress every one of them, so only a POSITIVE determination
/// that the focus can't take text is allowed to block delivery.
enum FocusVerdict: String, Equatable {
    case acceptsText
    case refusesText
    case unknown
}

/// Which *region* of an app has keyboard focus. A browser is really two text
/// surfaces in one window — the page, and the address bar — and both are valid
/// text fields, so "is a text field focused?" cannot tell them apart. Measured in
/// Safari: the address bar is an `AXTextField` (description "smart search field")
/// under `AXToolbar` → `AXWindow`, while page fields sit under an `AXWebArea`.
enum FocusRegion: String, Equatable {
    /// Inside the rendered page (`AXWebArea`).
    case webContent
    /// The app's own chrome — toolbar, address/search bar.
    case chrome
    /// An ordinary app UI element, neither of the above.
    case other
    /// Accessibility couldn't tell us. Never blocks (see `FocusVerdict`).
    case unknown
}

/// A fingerprint of *where* a dictation was started, captured at recording start
/// and re-read at delivery. Its job is to catch the cases the raw AX window
/// reference cannot: the same window still exists, but it is showing something
/// else now (new page, new tab, new document), or focus has jumped between the
/// page and the browser's address bar.
struct TargetFingerprint: Equatable {
    var windowTitle: String?
    /// `AXDocument` — a URL for browsers and document-based apps, nil elsewhere.
    var document: String?
    /// Which region of the app had focus.
    var region: FocusRegion = .unknown

    static let empty = TargetFingerprint(windowTitle: nil, document: nil, region: .unknown)

    var isEmpty: Bool { windowTitle == nil && document == nil && region == .unknown }
}

/// Whether the window that was dictated into is the one now focused. Like
/// `FocusVerdict`, `unknown` means "AX couldn't tell us" and never blocks.
enum WindowVerdict: String, Equatable {
    case matched
    case mismatched
    case unknown
}

/// What the delivery ladder actually observed, after activating and raising.
struct ObservedTarget: Equatable {
    /// PID of the app that is frontmost right now (nil if none could be read).
    var frontmostPID: pid_t?
    var fingerprint: TargetFingerprint
    var focus: FocusVerdict
    /// Only meaningful when a window was captured at recording start.
    var window: WindowVerdict = .unknown
}

/// The decision: insert, or hold the transcript for an explicit user "Insert".
enum DeliveryDecision: Equatable {
    case deliver
    case hold(DeliveryHoldReason)
}

/// The pure "is it safe to paste right now?" policy.
///
/// The whole point is to convert *silent wrong-target delivery* (text pasted into
/// some other app, or swallowed by a web page and lost) into a visible held
/// transcript the user can place deliberately. Every rule therefore errs toward
/// delivering when the evidence is ambiguous — holding is only for a positive,
/// provable mismatch.
enum DeliveryGuard {
    /// - Parameter verify: the user's "verify before inserting" setting. When off,
    ///   only the un-heuristic check survives — the target app must still exist —
    ///   and everything else is pasted as it was before strict delivery verification. This is the escape
    ///   hatch for an app whose Accessibility tree we misread; without it a bad
    ///   verdict would strand the user on the Insert button forever.
    static func decide(targetPID: pid_t?,
                       captured: TargetFingerprint,
                       observed: ObservedTarget,
                       verify: Bool = true) -> DeliveryDecision {
        guard let targetPID else { return .hold(.appGone) }
        guard verify else { return .deliver }

        // 1) The target must actually be frontmost. `activate()` is a request, not
        //    a guarantee — macOS can refuse it, and a synthetic Cmd+V always goes
        //    to whatever IS frontmost. Without this check a denied activation
        //    pastes the transcript into an unrelated app.
        if let front = observed.frontmostPID, front != targetPID {
            return .hold(.notFrontmost)
        }

        // 2) Right app, wrong window. `raiseWindow` is best-effort — some apps
        //    refuse to re-focus a window — and two windows of one app share a PID,
        //    so an app-level paste lands in whichever one is up. Only a positive
        //    mismatch blocks; `.unknown` (no window captured, or unreadable)
        //    keeps the previous app-level behavior.
        if observed.window == .mismatched {
            return .hold(.wrongWindow)
        }

        // 3) Same window, different content. Only compare when BOTH sides produced
        //    a document identity — most apps expose none, and a missing value must
        //    never be read as "it changed".
        if let was = captured.document, let now = observed.fingerprint.document,
           !was.isEmpty, !now.isEmpty, was != now {
            return .hold(.documentChanged)
        }

        // 4) Nothing focused that can take text. Note `.unknown` deliberately
        //    falls through to delivery — see `FocusVerdict`.
        if observed.focus == .refusesText {
            return .hold(.noTextFocus)
        }

        // 5) Focus jumped between regions — dictated into the page, but the
        //    address bar has focus now (or vice versa). Both are real text fields,
        //    so only this comparison catches it. Requires a positive reading on
        //    BOTH sides; `.unknown` on either never blocks.
        if captured.region != .unknown, observed.fingerprint.region != .unknown,
           captured.region != observed.fingerprint.region {
            return .hold(.focusMovedRegion)
        }

        return .deliver
    }
}
