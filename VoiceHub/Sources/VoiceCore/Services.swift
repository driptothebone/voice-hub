import AppKit
import ApplicationServices
import AVFoundation
import CoreAudio
import CoreGraphics
import Carbon
import Foundation

extension Services {
    // MARK: - Kokoro TTS

    static func captureSelectedText(completion: @escaping (SelectedTextCaptureResult) -> Void) {
        // Do not synthesize keystrokes (or touch the clipboard) without AX trust.
        guard requestAccessibilityAccessIfNeeded() else {
            completion(.permissionBlocked(.accessibility))
            return
        }
        let pasteboard = NSPasteboard.general
        let snapshot = capturePasteboardSnapshot()
        let initialChangeCount = pasteboard.changeCount

        let frontPreScript = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        appendDiagnostic("captureSelectedText: pre-AppleScript frontmost=\(frontPreScript) changeCount=\(initialChangeCount)")

        let script = NSAppleScript(source: """
            tell application "System Events" to keystroke "c" using command down
            """)
        var error: NSDictionary?
        script?.executeAndReturnError(&error)
        if let error {
            let result = SelectedTextCaptureResult.classify(
                text: "", accessibilityTrusted: AXIsProcessTrusted(), appleScriptError: error)
            // Log only the code, not script source, app identifiers or text.
            appendDiagnostic("captureSelectedText: AppleScript error code=\(error["NSAppleScriptErrorNumber"] ?? "unknown")")
            restorePasteboardSnapshot(snapshot)
            if case .permissionBlocked(let permission) = result {
                requestSelectionCapturePermission(permission)
            }
            completion(result)
            return
        } else {
            appendDiagnostic("captureSelectedText: AppleScript executed without error")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            let delta = pasteboard.changeCount - initialChangeCount
            let didChange = delta != 0
            let text = (didChange ? pasteboard.string(forType: .string) : nil) ?? ""
            appendDiagnostic("captureSelectedText: post-wait changeCountDelta=\(delta) textLen=\(text.count)")
            restorePasteboardSnapshot(snapshot)
            completion(SelectedTextCaptureResult.classify(
                text: text, accessibilityTrusted: AXIsProcessTrusted(), appleScriptError: nil))
        }
    }

    static func kokoroPauseResume() {
        let fm = FileManager.default
        let socketUp = fm.fileExists(atPath: Paths.mpvSocket)
        // The packaged build plays via afplay (no mpv socket); its playback is
        // signalled by the state file the speak script writes.
        guard socketUp || fm.fileExists(atPath: Paths.ttsStateFile) else { return }
        // Flip the shared state file so the Voice app's playback poll reflects
        // the pause immediately (mirrors kokoro-play.sh). Without this, the icon
        // and badge would keep showing "Playing" while audio is paused.
        let current = (try? String(contentsOfFile: Paths.ttsStateFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "playing"
        let next = current == "paused" ? "playing" : "paused"
        try? next.write(toFile: Paths.ttsStateFile, atomically: true, encoding: .utf8)
        DispatchQueue.global().async {
            let proc = Process()
            if socketUp {
                // Dev player (mpv): cycle pause over the IPC socket.
                proc.executableURL = URL(fileURLWithPath: Paths.systemPython)
                proc.arguments = [
                    "-c",
                    "import socket,json;s=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM);s.connect('\(Paths.mpvSocket)');s.send(json.dumps({'command':['cycle','pause']}).encode()+b'\\n');s.close()",
                ]
            } else {
                // Packaged player (afplay): no IPC — freeze/unfreeze the process.
                proc.executableURL = URL(fileURLWithPath: Paths.pkill)
                proc.arguments = [next == "paused" ? "-STOP" : "-CONT", "-f", "afplay.*kokoro-tts"]
            }
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
        }
    }

    /// Freeze or unfreeze Voice Hub's own afplay playback (Piper, previews):
    /// `-STOP` / `-CONT`. Kokoro's player is handled by `kokoroPauseResume`.
    static func signalVoiceHubPlayback(_ signal: String) {
        DispatchQueue.global().async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: Paths.pkill)
            proc.arguments = [signal, "-f", "afplay.*voicehub-"]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
            proc.waitUntilExit()
        }
    }

    static func kokoroStop() {
        DispatchQueue.global().async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: Paths.shell)
            proc.arguments = [Paths.kokoroStop]
            proc.environment = subprocessEnv
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
        }
    }

    /// Length of a recorded audio file from its header (no subprocess);
    /// nil when it cannot be read.
    static func audioFileSeconds(_ path: String) -> TimeInterval? {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
              file.processingFormat.sampleRate > 0 else { return nil }
        return Double(file.length) / file.processingFormat.sampleRate
    }


    // NOTE: the old `pasteText(_:targetPID:)` was replaced by
    // `deliverTranscript(_:targetPID:targetBundleID:)` above, which adds a
    // PID-reuse guard + Accessibility direct-insert and reuses the same clipboard
    // fallback helpers below. Don't reintroduce a second paste ladder here.

    static func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private static func capturePasteboardSnapshot() -> [NSPasteboardItem] {
        guard let items = NSPasteboard.general.pasteboardItems else { return [] }
        return items.map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        }
    }

    private static func restorePasteboardSnapshot(_ snapshot: [NSPasteboardItem]) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if !snapshot.isEmpty {
            pasteboard.writeObjects(snapshot)
        }
    }

    private static func pasteWithSystemEventsKeystroke() -> Bool {
        let script = NSAppleScript(source: """
            tell application "System Events"
                keystroke "v" using command down
            end tell
            """)
        var error: NSDictionary?
        script?.executeAndReturnError(&error)
        if let error {
            appendDiagnostic("pasteWithSystemEventsKeystroke error: \(error)")
        }
        return error == nil
    }

    private static func pasteWithSystemEventsMenu() -> Bool {
        let script = NSAppleScript(source: """
            tell application "System Events"
                tell (first application process whose frontmost is true)
                    click menu item "Paste" of menu "Edit" of menu bar 1
                end tell
            end tell
            """)
        var error: NSDictionary?
        script?.executeAndReturnError(&error)
        if let error {
            appendDiagnostic("pasteWithSystemEventsMenu error: \(error)")
        }
        return error == nil
    }

    private static var selectionCapturePromptGate = SelectionCapturePromptGate()

    private static func requestSelectionCapturePermission(_ permission: SelectionCapturePermission) {
        if permission == .accessibility {
            requestAccessibilityAccessIfNeeded()
            return
        }
        guard selectionCapturePromptGate.shouldPrompt(for: .automation) else { return }
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.systemevents")
        // Ask macOS, never grant or bypass. A previous denial may only be
        // changed by the owner in System Settings → Automation → System Events.
        let status = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, true)
        appendDiagnostic("Speak-selection: Automation prompt status=\(status)")
    }

    @discardableResult
    private static func requestAccessibilityAccessIfNeeded() -> Bool {
        if AXIsProcessTrusted() { return true }
        guard selectionCapturePromptGate.shouldPrompt(for: .accessibility) else { return false }
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        appendDiagnostic("Accessibility trusted=\(trusted)")
        return trusted
    }

    /// A full Cmd+V as a keyboard sends it: Command down, V down/up, Command
    /// up — not only the Command flag on V — so an app that tracks modifier
    /// state sees a real Command press.
    private static func postCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let commandKey: CGKeyCode = 0x37
        let vKey: CGKeyCode = 0x09
        let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: commandKey, keyDown: true)
        cmdDown?.flags = .maskCommand
        let vDown = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true)
        vDown?.flags = .maskCommand
        let vUp = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false)
        vUp?.flags = .maskCommand
        let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: commandKey, keyDown: false)
        cmdUp?.flags = []
        for event in [cmdDown, vDown, vUp, cmdUp] {
            event?.post(tap: .cgSessionEventTap)
        }
    }

    /// A short, distinct completion cue for a background dictation job.
    /// System UI sounds are used deliberately so the cue is clearly NOT the app's
    /// own TTS speech: `.done` = a job landed, `.attention` = it needs a manual
    /// Insert, `.error` = it failed. Optional (gated by a setting in the caller).
    enum Chime { case done, attention, error }

    static func playChime(_ chime: Chime) {
        let name: String
        switch chime {
        case .done:      name = "Glass"
        case .attention: name = "Funk"
        case .error:     name = "Basso"
        }
        NSSound(named: NSSound.Name(name))?.play()
    }

    static func activate(_ app: NSRunningApplication) {
        if #available(macOS 14.0, *) {
            app.activate(from: .current, options: [])
        } else {
            app.activate(options: [])
        }
    }

    // MARK: - Safe transcript delivery (original-target insertion)

    /// The outcome of trying to deliver a transcript to its original target,
    /// detailed enough for the UI to decide whether to offer a manual "Insert".
    enum InsertionOutcome {
        /// Written straight into the focused text element via Accessibility and
        /// PROVEN by reading the element back (`AXInsertPolicy`) — the user's
        /// clipboard was never touched. The best case.
        case insertedViaAX
        /// Fell back to the proven clipboard+paste path; the transcript is left
        /// on the clipboard (Open-Wispr behavior, deliberately not restored).
        case pastedViaClipboard(String)
        /// Every paste path was refused by macOS (no Accessibility / Automation
        /// grant). The transcript is on the clipboard and the user must press ⌘V.
        case copiedOnly
        /// The original target could not be PROVEN (app gone, or PID now belongs
        /// to a different app). Nothing was pasted anywhere and the clipboard is
        /// untouched — the caller should surface an explicit "Insert" action
        /// rather than risk pasting into the wrong app.
        case needsManualInsert(reason: String)
    }

    /// Resolve a captured target back to a live app, guarding against PID reuse:
    /// a job that sat in the queue may have had its PID recycled onto a different
    /// process, so if we recorded the bundle id it MUST still match.
    static func verifiedTargetApp(pid: pid_t?, bundleID: String?) -> NSRunningApplication? {
        guard let pid, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
            return nil
        }
        if let bundleID, let current = app.bundleIdentifier, current != bundleID {
            appendDiagnostic("target PID \(pid) reused: expected \(bundleID), now \(current)")
            return nil
        }
        return app
    }

    /// Chromium-based apps (Brave, Opera GX, Chrome, and every Electron app) ship
    /// a DEGRADED accessibility tree — they only build the full one once an
    /// assistive client asks for it by setting `AXManualAccessibility` on the
    /// application element. Until then the focused element is unreachable, so we
    /// can neither insert via Accessibility nor verify where a paste would land,
    /// which is exactly the "in the browser it just doesn't work" symptom.
    ///
    /// Every other app answers `kAXErrorAttributeUnsupported` (-25205) and is
    /// unaffected, so this is safe to call unconditionally. Chromium needs a beat
    /// to build the tree after the flag flips, hence the settle in the callers.
    static func unlockEnhancedAccessibility(pid: pid_t) {
        guard AXIsProcessTrusted() else { return }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    /// Frontmost PID, readable from any thread. `NSWorkspace` is a main-thread API;
    /// the delivery ladder runs on a background queue (it sleeps and AppleScripts),
    /// so hop to main for the read. No deadlock risk: delivery is always dispatched
    /// async FROM main, so main is never blocked waiting on us.
    static func frontmostPID() -> pid_t? {
        if Thread.isMainThread {
            return NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        return DispatchQueue.main.sync {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
    }

    /// Activate `app` and WAIT until macOS actually makes it frontmost.
    ///
    /// `activate()` is a request, not a guarantee — under the cooperative
    /// activation model macOS can simply decline it. The old code slept a flat
    /// 0.2s and pasted regardless, so a declined activation sent the synthetic
    /// Cmd+V into whatever app happened to be frontmost. Returns false when the
    /// target never came forward, which the caller turns into a held transcript.
    static func activateAndConfirm(_ app: NSRunningApplication,
                                   timeout: TimeInterval = 1.5) -> Bool {
        let pid = app.processIdentifier
        if frontmostPID() == pid { return true }
        activate(app)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if frontmostPID() == pid { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return frontmostPID() == pid
    }

    /// The Accessibility element for the app's currently-focused window, captured
    /// at recording start so delivery can raise the EXACT window later (two
    /// windows of one app share a PID; app-level targeting can't tell them apart).
    /// Returns nil when the app isn't AX-trusted or exposes no focused window —
    /// the caller then delivers at app level (prior behavior, no regression).
    static func focusedWindow(pid: pid_t) -> AXUIElement? {
        guard AXIsProcessTrusted() else { return nil }
        let appEl = AXUIElementCreateApplication(pid)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let win = winRef, CFGetTypeID(win) == AXUIElementGetTypeID()
        else { return nil }
        return (win as! AXUIElement)
    }

    /// Bring a specific captured window forward before inserting, so both the AX
    /// direct-insert and the clipboard Cmd+V land in that window.
    /// Best-effort: raising or focus-setting can fail on some apps; we ignore the
    /// errors and fall through to app-level focus.
    private static func raiseWindow(_ window: AXUIElement, pid: pid_t) {
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, window)
        AXUIElementSetAttributeValue(appEl, kAXMainWindowAttribute as CFString, window)
    }

    /// Did the window we dictated into actually end up focused? Raising is only a
    /// request — apps may decline — and two windows of one app share a PID, so
    /// without this readback an app-level paste silently lands in the wrong window
    /// (the "wrong window" failure this guard prevents).
    ///
    /// `.unknown` when no window was captured or the focused window can't be read;
    /// that keeps the pre-existing app-level behavior for apps AX can't inspect.
    static func verifyFocusedWindow(pid: pid_t, expected: AXUIElement?) -> WindowVerdict {
        guard let expected, AXIsProcessTrusted() else { return .unknown }
        guard let current = focusedWindow(pid: pid) else { return .unknown }
        return CFEqual(current, expected) ? .matched : .mismatched
    }

    /// Attributes that mark an element as a real text entry regardless of the role
    /// it reports. This matters more than the role: some chat apps report
    /// `AXStaticText`, while terminals may report `AXTextArea` with `AXSelectedText`
    /// NOT settable — both take a Cmd+V perfectly well. Role alone would misjudge
    /// them, so presence of a caret/selection/length concept is the real signal.
    private static let textEntrySignals: Set<String> = [
        kAXSelectedTextRangeAttribute as String,
        kAXNumberOfCharactersAttribute as String,
        kAXInsertionPointLineNumberAttribute as String,
        kAXSelectedTextAttribute as String,
    ]

    /// Roles that are text entries even if they expose none of the signals above.
    private static let textEntryRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField",
    ]

    /// Can the thing that currently has keyboard focus in `pid` accept pasted text?
    ///
    /// Returns `.unknown` whenever Accessibility can't answer — no trust, no
    /// focused element readable, no attribute list. That is NOT a refusal: many
    /// apps expose nothing useful and have always accepted the clipboard paste
    /// fine, so only a positive "this is not a text entry" blocks delivery.
    static func probeFocusAcceptsText(pid: pid_t) -> FocusVerdict {
        guard AXIsProcessTrusted() else { return .unknown }
        let appEl = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef, CFGetTypeID(focused) == AXUIElementGetTypeID()
        else { return .unknown }
        let element = focused as! AXUIElement

        var namesRef: CFArray?
        guard AXUIElementCopyAttributeNames(element, &namesRef) == .success,
              let names = namesRef as? [String], !names.isEmpty
        else { return .unknown }

        if !Set(names).isDisjoint(with: textEntrySignals) { return .acceptsText }

        var roleRef: CFTypeRef?
        let role = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success
            ? (roleRef as? String) : nil
        if let role, textEntryRoles.contains(role) { return .acceptsText }

        // A readable element that exposes no caret, no selection, no length and no
        // text role: a web body, a button, a list row. A Cmd+V here goes nowhere.
        // Deliberately NOT logged here — the caller polls this up to 6 times per
        // delivery, and logs the final verdict once with full context.
        return .refusesText
    }

    /// Which region of the app owns keyboard focus, by walking the Accessibility
    /// ancestry of the focused element until a landmark appears.
    ///
    /// This exists because a browser window contains TWO text surfaces — the page
    /// and the address bar — and both are genuine text fields, so a "does the
    /// focus accept text?" check happily approves pasting a transcript into the
    /// URL bar. Measured in Safari: the address bar is an `AXTextField` described
    /// as "smart search field", parented `AXGroup` → `AXToolbar` → `AXWindow`,
    /// while page fields live under an `AXWebArea`.
    static func focusRegion(pid: pid_t) -> FocusRegion {
        guard AXIsProcessTrusted() else { return .unknown }
        let appEl = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef, CFGetTypeID(focused) == AXUIElementGetTypeID()
        else { return .unknown }

        var current: AXUIElement? = (focused as! AXUIElement)
        var depth = 0
        while let element = current, depth < 12 {
            var roleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
               let role = roleRef as? String {
                if role == "AXWebArea" { return .webContent }
                if role == "AXToolbar" { return .chrome }
                // Reached the window/app without seeing either landmark: an
                // ordinary native UI, which is the overwhelming majority of apps.
                if role == "AXWindow" || role == "AXApplication" { return .other }
            }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parent = parentRef, CFGetTypeID(parent) == AXUIElementGetTypeID()
            else { return .other }
            current = (parent as! AXUIElement)
            depth += 1
        }
        return .unknown
    }

    /// Read the identity of what a window is currently SHOWING (title + AXDocument,
    /// which browsers and document apps populate with the URL/path). The raw AX
    /// window reference can't catch a navigation — the window object stays the
    /// same while the page under it changes completely — so this is what detects
    /// "you dictated into a different page than the one that's up now".
    static func fingerprint(pid: pid_t, window: AXUIElement?) -> TargetFingerprint {
        guard AXIsProcessTrusted() else { return .empty }
        let target: AXUIElement
        if let window {
            target = window
        } else if let focused = focusedWindow(pid: pid) {
            target = focused
        } else {
            return .empty
        }
        func string(_ attribute: String) -> String? {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(target, attribute as CFString, &ref) == .success,
                  let value = ref as? String, !value.isEmpty
            else { return nil }
            return value
        }
        return TargetFingerprint(windowTitle: string(kAXTitleAttribute as String),
                                 document: string("AXDocument"),
                                 region: focusRegion(pid: pid))
    }

    /// Deliver `text` to the app that was frontmost when recording started.
    ///
    /// Ladder: verify the target app → unlock Chromium's AX tree → activate and
    /// CONFIRM it came forward → raise the exact captured window → prove the
    /// destination still matches what was captured → Accessibility insert (no
    /// clipboard; counts only when read back, skipped for Electron) → guarded
    /// clipboard paste. Anything unproven is held for an
    /// explicit user Insert rather than pasted somewhere it doesn't belong.
    static func deliverTranscript(_ text: String, targetPID: pid_t?, targetBundleID: String?,
                                  targetWindow: AXUIElement? = nil,
                                  targetName: String = "",
                                  capturedFingerprint: TargetFingerprint = .empty,
                                  verify: Bool = true) -> InsertionOutcome {
        guard let app = verifiedTargetApp(pid: targetPID, bundleID: targetBundleID) else {
            return .needsManualInsert(reason: DeliveryHoldReason.appGone.localized(target: targetName))
        }
        let pid = app.processIdentifier

        // Chromium (Brave / Opera GX / Electron) hands out a stub AX tree until
        // asked for the real one. Do it BEFORE activating so the tree is being
        // built while the window comes forward.
        unlockEnhancedAccessibility(pid: pid)

        // Wait for the activation to actually take effect instead of sleeping a
        // fixed 0.2s and hoping — a declined activation used to paste into a
        // completely unrelated app.
        let cameForward = activateAndConfirm(app)

        // Raise the exact window recorded-from (if captured) so the insert can't
        // land in a sibling window of the same app, then CONFIRM it took — a
        // raise that silently failed is precisely how a transcript ends up in the
        // wrong window. Retry once; some apps need a beat after activation.
        var windowVerdict = WindowVerdict.unknown
        if let targetWindow, AXIsProcessTrusted() {
            for attempt in 0..<2 {
                raiseWindow(targetWindow, pid: pid)
                Thread.sleep(forTimeInterval: attempt == 0 ? 0.12 : 0.25)
                windowVerdict = verifyFocusedWindow(pid: pid, expected: targetWindow)
                if windowVerdict != .mismatched { break }
            }
        }

        // Give a freshly-unlocked Chromium tree, or a just-raised window, a short
        // grace period to settle before judging where the focus is. Poll rather
        // than sleep a flat interval so the common case stays fast.
        var focus = probeFocusAcceptsText(pid: pid)
        if focus != .acceptsText {
            let deadline = Date().addingTimeInterval(0.6)
            while Date() < deadline, focus != .acceptsText {
                Thread.sleep(forTimeInterval: 0.1)
                focus = probeFocusAcceptsText(pid: pid)
            }
        }

        let observed = ObservedTarget(frontmostPID: cameForward ? pid : frontmostPID(),
                                      fingerprint: fingerprint(pid: pid, window: targetWindow),
                                      focus: focus,
                                      window: windowVerdict)
        switch DeliveryGuard.decide(targetPID: pid, captured: capturedFingerprint,
                                    observed: observed, verify: verify) {
        case .hold(let reason):
            appendDiagnostic("delivery held (\(reason.rawValue)) target=\(targetName) pid=\(pid) "
                             + "front=\(observed.frontmostPID.map(String.init) ?? "-") "
                             + "window=\(windowVerdict.rawValue) focus=\(focus.rawValue) "
                             + "region=\(observed.fingerprint.region.rawValue)/was=\(capturedFingerprint.region.rawValue) "
                             + "documentChanged=\(observed.fingerprint.document != capturedFingerprint.document)")
            return .needsManualInsert(reason: reason.localized(target: targetName))
        case .deliver:
            // Record destination application and delivery verdicts without
            // persisting the document identifier.
            appendDiagnostic("delivery approved target=\(targetName) pid=\(pid) "
                             + "window=\(windowVerdict.rawValue) focus=\(focus.rawValue) "
                             + "documentPresent=\(observed.fingerprint.document != nil)")
        }

        // 1) Accessibility direct insert — replaces the selection / inserts at the
        //    caret without ever touching the clipboard. It counts as inserted
        //    ONLY when a read-back proves the text landed (#78: VS Code answers
        //    the write with success and drops it). Electron apps skip it.
        // 2) Proven clipboard+keystroke fallback (leaves the transcript on the
        //    clipboard by design; Copy Last recovers it). Electron apps get the
        //    CoreGraphics Cmd+V first. An unproven AX write waits up to ~0.5 s,
        //    so the delivery guard runs again on a FRESH observation (actual
        //    frontmost app, window, fingerprint, focus) before the clipboard or
        //    any keystroke is used — see `FinalDelivery`.
        let isElectron = AXInsertPolicy.isElectronApp(bundleID: app.bundleIdentifier, bundleURL: app.bundleURL)
        let steps = FinalDeliverySteps(
            axInsert: {
                let axResult = insertViaAX(text, pid: pid, isElectron: isElectron)
                appendDiagnostic("AX insert \(axResult.logLabel) target=\(targetName) pid=\(pid) electron=\(isElectron)")
                return axResult
            },
            observeNow: {
                // Observe only: this must not change what is in front.
                var verdict = WindowVerdict.unknown
                if let targetWindow, AXIsProcessTrusted() {
                    verdict = verifyFocusedWindow(pid: pid, expected: targetWindow)
                }
                return ObservedTarget(frontmostPID: frontmostPID(),
                                      fingerprint: fingerprint(pid: pid, window: targetWindow),
                                      focus: probeFocusAcceptsText(pid: pid),
                                      window: verdict)
            },
            copy: {
                copyText(text)
                requestAccessibilityAccessIfNeeded()
            },
            paste: { method in
                let posted: Bool
                switch method {
                case .systemEventsKeystroke:
                    posted = pasteWithSystemEventsKeystroke()
                case .systemEventsMenu:
                    posted = pasteWithSystemEventsMenu()
                case .coreGraphics:
                    posted = CGPreflightPostEventAccess() || CGRequestPostEventAccess()
                    if posted { postCommandV() }
                }
                if posted {
                    // Where the keystroke went, for "pasted but nothing appeared"
                    // reports (#78, item 4). The job line carries the method.
                    appendDiagnostic("paste posted (\(method.rawValue)) pid=\(pid) "
                                     + "front=\(frontmostPID().map(String.init) ?? "-")")
                }
                return posted
            },
            log: { appendDiagnostic($0 + " target=\(targetName)") })

        switch FinalDelivery.run(isElectron: isElectron, targetPID: pid, captured: capturedFingerprint,
                                 verify: verify, axTrusted: AXIsProcessTrusted(), steps: steps) {
        case .insertedViaAX:
            return .insertedViaAX
        case .held(let reason):
            return .needsManualInsert(reason: reason.localized(target: targetName))
        case .pasted(let method):
            return .pastedViaClipboard(method.attemptedStatus)
        case .copiedOnly:
            return .copiedOnly
        }
    }

    /// The AX step of delivery: find the focused element of `pid` and hand it
    /// to `AXInsertPolicy.attempt`, which decides whether to write and proves
    /// the result by reading the element back. Never touches the clipboard.
    private static func insertViaAX(_ text: String, pid: pid_t, isElectron: Bool) -> AXInsertResult {
        AXInsertPolicy.attempt(text, isElectron: isElectron, element: {
            let appEl = AXUIElementCreateApplication(pid)
            var focusedRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
                  let focused = focusedRef,
                  CFGetTypeID(focused) == AXUIElementGetTypeID()
            else { return nil }
            return FocusedAXText(element: focused as! AXUIElement)
        })
    }

    /// `AXTextElement` over a live focused `AXUIElement`.
    private struct FocusedAXText: AXTextElement {
        let element: AXUIElement

        func snapshot() -> AXTextSnapshot {
            var valueRef: CFTypeRef?
            let value = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success
                ? (valueRef as? String) : nil

            var rangeRef: CFTypeRef?
            var selection: AXTextRange?
            if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
               let raw = rangeRef, CFGetTypeID(raw) == AXValueGetTypeID() {
                var range = CFRange()
                if AXValueGetValue(raw as! AXValue, .cfRange, &range) {
                    selection = AXTextRange(location: range.location, length: range.length)
                }
            }

            var countRef: CFTypeRef?
            let count = AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success
                ? (countRef as? NSNumber)?.intValue : nil

            return AXTextSnapshot(value: value, selection: selection, characterCount: count)
        }

        func isSelectedTextSettable() -> Bool {
            // Prefer replacing the current selection (an empty selection =
            // insert at the caret). Only attempt it if the element declares it
            // settable.
            var settable: DarwinBoolean = false
            return AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success
                && settable.boolValue
        }

        func setSelectedText(_ text: String) -> Bool {
            let result = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef)
            if result != .success {
                appendDiagnostic("AX insert failed (err \(result.rawValue))")
                return false
            }
            return true
        }
    }

    // MARK: - Audio device selection (user-chosen mic / speaker)

    /// A selectable audio device. `uid` is the stable persistent identifier
    /// (survives unplug/reboot); the numeric AudioDeviceID is transient and is
    /// resolved from the uid at use time.
    struct AudioDeviceOption: Identifiable, Hashable {
        let uid: String
        let name: String
        var id: String { uid }
    }

    static func availableInputDevices() -> [AudioDeviceOption] {
        deviceOptions(scope: kAudioDevicePropertyScopeInput)
    }

    static func availableOutputDevices() -> [AudioDeviceOption] {
        deviceOptions(scope: kAudioDevicePropertyScopeOutput)
    }

    private static func deviceOptions(scope: AudioObjectPropertyScope) -> [AudioDeviceOption] {
        allDeviceIDs().compactMap { id in
            guard channelCount(for: id, scope: scope) > 0,
                  let uid = deviceUID(id) else { return nil }
            return AudioDeviceOption(uid: uid, name: audioDeviceName(id))
        }
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        allDeviceIDs().first { deviceUID($0) == uid }
    }

    /// Existence alone is insufficient (e.g. an output-only display).
    static func usableRecordingInput(
        uid: String,
        resolve: (String) -> AudioDeviceID? = recordingDeviceID,
        isAlive: (AudioDeviceID) -> Bool = recordingDeviceIsAlive,
        inputChannels: (AudioDeviceID) -> Int = { channelCount(for: $0, scope: kAudioDevicePropertyScopeInput) }
    ) -> AudioDeviceID? {
        guard let id = resolve(uid), id != kAudioObjectUnknown,
              isAlive(id), inputChannels(id) > 0 else { return nil }
        return id
    }

    private static func recordingDeviceID(uid: String) -> AudioDeviceID? {
        let resolvedUID = uid.isEmpty ? defaultDeviceUID(input: true) : uid
        return resolvedUID.flatMap { deviceID(forUID: $0) }
    }

    private static func recordingDeviceIsAlive(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &alive) == noErr && alive != 0
    }

    /// The UID of the Mac's current default input or output device. Read only:
    /// Voice Hub never changes the system default.
    static func defaultDeviceUID(input: Bool) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        return deviceUID(deviceID)
    }

    private static func deviceUID(_ deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &unmanaged)
        guard status == noErr, let unmanaged else { return nil }
        return unmanaged.takeRetainedValue() as String
    }


    private static func allDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size
        ) == noErr else { return [] }

        let deviceCount = Int(size) / MemoryLayout<AudioDeviceID>.size
        guard deviceCount > 0 else { return [] }

        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceIDs
        ) == noErr else { return [] }
        return deviceIDs
    }

    private static func audioDeviceName(_ deviceID: AudioDeviceID) -> String {
        var unmanagedName: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &size,
            &unmanagedName
        )
        guard status == noErr, let unmanagedName else {
            return "Audio Device \(deviceID)"
        }
        return unmanagedName.takeRetainedValue() as String
    }

    private static func channelCount(for deviceID: AudioDeviceID,
                                     scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr else {
            return 0
        }

        guard size >= MemoryLayout<AudioBufferList>.size else { return 0 }

        let rawPointer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPointer.deallocate() }

        let bufferList = rawPointer.assumingMemoryBound(to: AudioBufferList.self)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, bufferList) == noErr else {
            return 0
        }

        return UnsafeMutableAudioBufferListPointer(bufferList)
            .reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
