import XCTest
@testable import VoiceCore

/// #78: an AX write never counts as inserted without a read-back that shows
/// the text, and Electron editors (VS Code, Cursor, …) skip the AX write and
/// get the clipboard paste.
final class AXInsertVerificationTests: XCTestCase {

    /// A focused text element. `applies` decides what a successful write does:
    /// nothing (VS Code), splice the text in, or something else.
    private final class FakeTextElement: AXTextElement {
        var text: String
        var selection: AXTextRange
        var readable = true
        var exposesValue = true
        var settable = true
        var writeSucceeds = true
        /// Number of read-backs before an accepted write shows (late apply).
        var applyAfterReads = 0
        var ignoresWrite = false
        private(set) var writes: [String] = []
        private var pending: String?
        private var readsSinceWrite = 0

        init(text: String, selection: AXTextRange) {
            self.text = text
            self.selection = selection
        }

        func snapshot() -> AXTextSnapshot {
            if let pending {
                if readsSinceWrite >= applyAfterReads {
                    apply(pending)
                    self.pending = nil
                }
                readsSinceWrite += 1
            }
            guard readable else { return .unreadable }
            return AXTextSnapshot(value: exposesValue ? text : nil,
                                  selection: selection,
                                  characterCount: (text as NSString).length)
        }

        func isSelectedTextSettable() -> Bool { settable }

        func setSelectedText(_ text: String) -> Bool {
            writes.append(text)
            guard writeSucceeds else { return false }
            if !ignoresWrite {
                pending = text
                readsSinceWrite = 0
            }
            return true
        }

        private func apply(_ inserted: String) {
            let ns = text as NSString
            text = ns.replacingCharacters(in: NSRange(location: selection.location, length: selection.length),
                                          with: inserted)
            selection = AXTextRange(location: selection.location + (inserted as NSString).length, length: 0)
        }
    }

    private func run(_ element: FakeTextElement?, text: String = "hello world",
                     isElectron: Bool = false) -> (AXInsertResult, [TimeInterval]) {
        var slept: [TimeInterval] = []
        let result = AXInsertPolicy.attempt(text, isElectron: isElectron,
                                            element: { element },
                                            sleep: { slept.append($0) })
        return (result, slept)
    }

    // MARK: - The VS Code bug

    func testAXSuccessWithTextUnchangedFallsBackToPaste() {
        // The reported case: the app answers the write with success and drops
        // it. The old ladder returned .insertedViaAX here and never pasted.
        let element = FakeTextElement(text: "let x = 1\n", selection: AXTextRange(location: 10, length: 0))
        element.ignoresWrite = true
        let (result, slept) = run(element)
        XCTAssertEqual(element.writes, ["hello world"], "the write was attempted")
        XCTAssertEqual(result, .unchanged)
        XCTAssertFalse(result.inserted, "unchanged text must fall through to the paste")
        XCTAssertEqual(slept, AXInsertPolicy.defaultSettle, "it waits the whole settle window before giving up")
    }

    func testVSCodeBundleIDSkipsTheAXWriteAndPastes() {
        let element = FakeTextElement(text: "", selection: AXTextRange(location: 0, length: 0))
        let isElectron = AXInsertPolicy.isElectronApp(bundleID: "com.microsoft.VSCode", bundleURL: nil,
                                                      fileExists: { _ in false })
        XCTAssertTrue(isElectron)
        let (result, _) = run(element, isElectron: isElectron)
        XCTAssertEqual(result, .skippedElectron)
        XCTAssertFalse(result.inserted)
        XCTAssertTrue(element.writes.isEmpty, "an Electron app never gets the AX write")
    }

    func testKnownElectronEditorBundleIDs() {
        for id in ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.vscodium",
                   "com.todesktop.230313mzl4w4u92"] {
            XCTAssertTrue(AXInsertPolicy.isElectronApp(bundleID: id, bundleURL: nil, fileExists: { _ in false }), id)
        }
        for id in ["com.apple.TextEdit", "com.apple.Safari", "com.google.Chrome", "com.apple.dt.Xcode"] {
            XCTAssertFalse(AXInsertPolicy.isElectronApp(bundleID: id, bundleURL: nil, fileExists: { _ in false }), id)
        }
        XCTAssertFalse(AXInsertPolicy.isElectronApp(bundleID: nil, bundleURL: nil))
    }

    func testAnyAppBundlingTheElectronFrameworkIsElectron() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("axinsert-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let electronApp = root.appendingPathComponent("Some Editor.app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: electronApp.appendingPathComponent(AXInsertPolicy.electronFrameworkPath, isDirectory: true),
            withIntermediateDirectories: true)
        let nativeApp = root.appendingPathComponent("Native.app", isDirectory: true)
        try FileManager.default.createDirectory(at: nativeApp.appendingPathComponent("Contents/Frameworks"),
                                                withIntermediateDirectories: true)

        XCTAssertTrue(AXInsertPolicy.isElectronApp(bundleID: "com.example.someeditor", bundleURL: electronApp))
        XCTAssertFalse(AXInsertPolicy.isElectronApp(bundleID: "com.example.native", bundleURL: nativeApp))
    }

    func testElectronPastesWithCoreGraphicsFirstOthersKeepTheOldOrder() {
        XCTAssertEqual(AXInsertPolicy.pasteOrder(isElectron: true),
                       [.coreGraphics, .systemEventsKeystroke, .systemEventsMenu])
        XCTAssertEqual(AXInsertPolicy.pasteOrder(isElectron: false),
                       [.systemEventsKeystroke, .systemEventsMenu, .coreGraphics])
    }

    // MARK: - Proven inserts still count

    func testVerifiedWhenTheReadBackShowsTheText() {
        let element = FakeTextElement(text: "Dear Sam, ", selection: AXTextRange(location: 10, length: 0))
        let (result, slept) = run(element)
        XCTAssertEqual(result, .verified)
        XCTAssertTrue(result.inserted)
        XCTAssertEqual(element.text, "Dear Sam, hello world")
        XCTAssertEqual(slept.count, 1, "a proven insert stops waiting at the first read")
    }

    func testReplacingASelectionIsVerified() {
        let element = FakeTextElement(text: "one TWO three", selection: AXTextRange(location: 4, length: 3))
        let (result, _) = run(element, text: "two")
        XCTAssertEqual(result, .verified)
        XCTAssertEqual(element.text, "one two three")
    }

    func testLateApplyIsSeenWithinTheSettleWindow() {
        let element = FakeTextElement(text: "", selection: AXTextRange(location: 0, length: 0))
        element.applyAfterReads = 2
        let (result, slept) = run(element)
        XCTAssertEqual(result, .verified)
        XCTAssertEqual(slept.count, 3)
    }

    func testLengthAndCaretProveTheInsertWhenTheValueIsHidden() {
        let element = FakeTextElement(text: "abc", selection: AXTextRange(location: 3, length: 0))
        element.exposesValue = false
        XCTAssertEqual(run(element).0, .verified)

        let ignoring = FakeTextElement(text: "abc", selection: AXTextRange(location: 3, length: 0))
        ignoring.exposesValue = false
        ignoring.ignoresWrite = true
        XCTAssertEqual(run(ignoring).0, .unchanged)
    }

    func testEmojiAndAccentsUseUTF16Offsets() {
        let element = FakeTextElement(text: "Café 👋 ", selection: AXTextRange(location: 8, length: 0))
        let (result, _) = run(element, text: "à bientôt 🎉")
        XCTAssertEqual(result, .verified)
        XCTAssertEqual(element.text, "Café 👋 à bientôt 🎉")
    }

    // MARK: - Never trust, never write blind

    func testUnreadableFocusIsNeverWrittenBlind() {
        // A write nobody can read back could land AND be followed by the paste,
        // typing the text twice. So it is not attempted at all.
        let element = FakeTextElement(text: "x", selection: AXTextRange(location: 1, length: 0))
        element.readable = false
        let (result, _) = run(element)
        XCTAssertEqual(result, .skippedUnreadable)
        XCTAssertTrue(element.writes.isEmpty)
        XCTAssertFalse(result.inserted)
    }

    func testNoFocusedElementNotSettableOrRefusedAllPaste() {
        XCTAssertEqual(run(nil).0, .noFocusedElement)

        let locked = FakeTextElement(text: "", selection: AXTextRange(location: 0, length: 0))
        locked.settable = false
        XCTAssertEqual(run(locked).0, .notSettable)
        XCTAssertTrue(locked.writes.isEmpty)

        let refusing = FakeTextElement(text: "", selection: AXTextRange(location: 0, length: 0))
        refusing.writeSucceeds = false
        XCTAssertEqual(run(refusing).0, .writeRefused)

        for result in [AXInsertResult.noFocusedElement, .notSettable, .writeRefused, .skippedUnreadable,
                       .skippedElectron, .unchanged, .unverifiable] {
            XCTAssertFalse(result.inserted, "\(result)")
        }
    }

    func testTextAlreadyInTheDocumentIsNotProof() {
        let before = AXTextSnapshot(value: "hello world", selection: AXTextRange(location: 11, length: 0),
                                    characterCount: 11)
        XCTAssertEqual(AXInsertPolicy.check(text: "hello world", before: before, after: before), .unchanged)
    }

    func testSameTextReplacingAnIdenticalSelectionNeedsTheCaretToMove() {
        let before = AXTextSnapshot(value: "say hello", selection: AXTextRange(location: 4, length: 5),
                                    characterCount: 9)
        XCTAssertEqual(AXInsertPolicy.check(text: "hello", before: before, after: before), .unchanged)
        var moved = before
        moved.selection = AXTextRange(location: 9, length: 0)
        XCTAssertEqual(AXInsertPolicy.check(text: "hello", before: before, after: moved), .verified)
    }

    func testCaretMovementAloneNeverProvesAbsentText() {
        // Unchanged readable "abcdef", requested "xyz" (not in the document).
        // A selection that merely became a caret at its end is not an insert.
        let unchanged = "abcdef"
        let selected = AXTextSnapshot(value: unchanged, selection: AXTextRange(location: 0, length: 3),
                                      characterCount: 6)
        var caretAtEnd = selected
        caretAtEnd.selection = AXTextRange(location: 3, length: 0)
        XCTAssertEqual(AXInsertPolicy.check(text: "xyz", before: selected, after: caretAtEnd), .unchanged)

        // Plain caret (0,0) → (3,0), same text.
        let caret = AXTextSnapshot(value: unchanged, selection: AXTextRange(location: 0, length: 0),
                                   characterCount: 6)
        var moved = caret
        moved.selection = AXTextRange(location: 3, length: 0)
        XCTAssertEqual(AXInsertPolicy.check(text: "xyz", before: caret, after: moved), .unchanged)

        // Same shape but the requested text is not what the selection held.
        XCTAssertEqual(AXInsertPolicy.check(text: "abX", before: selected, after: caretAtEnd), .unchanged)
    }

    func testGenuineIdenticalReplacementStillVerifiesOnlyWhenTheSpliceIsTheValue() {
        // "abc" selected in "abcdef", requested "abc": splice == unchanged value,
        // caret moved to the end of the insert.
        let selected = AXTextSnapshot(value: "abcdef", selection: AXTextRange(location: 0, length: 3),
                                      characterCount: 6)
        var caretAtEnd = selected
        caretAtEnd.selection = AXTextRange(location: 3, length: 0)
        XCTAssertEqual(AXInsertPolicy.check(text: "abc", before: selected, after: caretAtEnd), .verified)
        // Without the caret move it is still just unchanged.
        XCTAssertEqual(AXInsertPolicy.check(text: "abc", before: selected, after: selected), .unchanged)
    }

    func testAChangeThatDoesNotShowTheTextIsNotProof() {
        let before = AXTextSnapshot(value: "abc", selection: AXTextRange(location: 3, length: 0), characterCount: 3)
        let after = AXTextSnapshot(value: "abcd", selection: AXTextRange(location: 4, length: 0), characterCount: 4)
        XCTAssertEqual(AXInsertPolicy.check(text: "hello", before: before, after: after), .unverifiable)
        XCTAssertEqual(AXInsertPolicy.check(text: "hello", before: before, after: .unreadable), .unverifiable)
    }

    func testWhitespaceAdjustedInsertStillCounts() {
        let before = AXTextSnapshot(value: "Hi.", selection: AXTextRange(location: 3, length: 0), characterCount: 3)
        let after = AXTextSnapshot(value: "Hi. Next line", selection: AXTextRange(location: 13, length: 0),
                                   characterCount: 13)
        XCTAssertEqual(AXInsertPolicy.check(text: "Next line ", before: before, after: after), .verified)
    }

    func testOutOfRangeSelectionDoesNotCrash() {
        XCTAssertNil(AXInsertPolicy.splice("abc", range: AXTextRange(location: 2, length: 5), with: "x"))
        XCTAssertNil(AXInsertPolicy.splice("abc", range: AXTextRange(location: -1, length: 0), with: "x"))
    }

    // MARK: - Log wording

    func testLogSaysAttemptedUnlessVerifiedAndNeverCarriesText() {
        XCTAssertEqual(AXInsertResult.verified.logLabel, "verified")
        for result in [AXInsertResult.unchanged, .unverifiable, .writeRefused] {
            XCTAssertTrue(result.logLabel.hasPrefix("attempted"), result.logLabel)
            XCTAssertFalse(result.logLabel.contains("verified"), result.logLabel)
        }
        for result in [AXInsertResult.skippedElectron, .noFocusedElement, .skippedUnreadable, .notSettable] {
            XCTAssertTrue(result.logLabel.hasPrefix("skipped"), result.logLabel)
        }
        for method in [PasteMethod.systemEventsKeystroke, .systemEventsMenu, .coreGraphics] {
            XCTAssertTrue(method.attemptedStatus.hasPrefix("Paste attempted via "), method.attemptedStatus)
            XCTAssertTrue(method.attemptedStatus.hasSuffix("(unverified)"), method.attemptedStatus)
        }
    }

    // MARK: - Wiring (reads the Mac source; the AppKit side does not build on Linux)

    func testDeliveryLadderOnlyReportsAnAXInsertAfterProof() throws {
        let source = try servicesSource()
        let start = try XCTUnwrap(source.range(of: "static func deliverTranscript("))
        let end = try XCTUnwrap(source.range(of: "// MARK: - Audio device selection", range: start.upperBound..<source.endIndex))
        let ladder = String(source[start.lowerBound..<end.lowerBound])

        XCTAssertTrue(ladder.contains("AXInsertPolicy.isElectronApp(bundleID: app.bundleIdentifier, bundleURL: app.bundleURL)"))
        XCTAssertTrue(ladder.contains("AXInsertPolicy.attempt("))
        XCTAssertTrue(ladder.contains("FinalDelivery.run(isElectron: isElectron, targetPID: pid, captured: capturedFingerprint,"))
        XCTAssertTrue(ladder.contains("verify: verify, axTrusted: AXIsProcessTrusted(), steps: steps)"),
                      "the user's verify setting reaches the re-check")
        XCTAssertTrue(ladder.contains("case .insertedViaAX:\n            return .insertedViaAX"))
        XCTAssertEqual(ladder.components(separatedBy: "return .insertedViaAX").count, 2,
                       "exactly one place may report an AX insert")
        XCTAssertFalse(ladder.contains("\"Pasted via"), "paste statuses come from PasteMethod.attemptedStatus")

        // The fresh observation reads the REAL frontmost app (not the
        // `cameForward` assumption of the first guard) and does not raise.
        let observeStart = try XCTUnwrap(ladder.range(of: "observeNow: {"))
        let observeEnd = try XCTUnwrap(ladder.range(of: "copy: {", range: observeStart.upperBound..<ladder.endIndex))
        let observe = String(ladder[observeStart.lowerBound..<observeEnd.lowerBound])
        XCTAssertTrue(observe.contains("frontmostPID: frontmostPID()"))
        XCTAssertTrue(observe.contains("fingerprint: fingerprint(pid: pid, window: targetWindow)"))
        XCTAssertTrue(observe.contains("focus: probeFocusAcceptsText(pid: pid)"))
        XCTAssertTrue(observe.contains("verifyFocusedWindow(pid: pid, expected: targetWindow)"))
        XCTAssertFalse(observe.contains("cameForward"))
        XCTAssertFalse(observe.contains("raiseWindow") || observe.contains("activate"))
        XCTAssertTrue(ladder.contains("insertViaAX(_ text: String, pid: pid_t, isElectron: Bool) -> AXInsertResult"))
        XCTAssertFalse(source.contains("insertViaAX(_ text: String, pid: pid_t) -> Bool"),
                       "the unverified Bool insertViaAX is gone")
    }

    private func servicesSource() throws -> String {
        let packageRoot = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: packageRoot.appendingPathComponent("Sources/VoiceCore/Services.swift"),
                          encoding: .utf8)
    }
}

/// After an unproven AX write the delivery guard runs again on a FRESH
/// observation before the clipboard or any keystroke is used (#78 review).
/// Pure seam tests: no AppKit, runs on Linux.
final class FinalDeliveryRecheckTests: XCTestCase {

    private let target: pid_t = 4242

    /// An editor that accepts the write and drops it (VS Code behavior).
    private struct DroppingElement: AXTextElement {
        func snapshot() -> AXTextSnapshot {
            AXTextSnapshot(value: "let x = 1\n", selection: AXTextRange(location: 10, length: 0),
                           characterCount: 10)
        }
        func isSelectedTextSettable() -> Bool { true }
        func setSelectedText(_ text: String) -> Bool { true }
    }

    private final class Recorder {
        var events: [String] = []
        var logs: [String] = []
        var pasteAvailable: Set<PasteMethod> = [.systemEventsKeystroke, .systemEventsMenu, .coreGraphics]
        var observations = 0
    }

    private func observed(front: pid_t? = 4242, doc: String? = nil, title: String? = nil,
                          focus: FocusVerdict = .acceptsText, window: WindowVerdict = .unknown,
                          region: FocusRegion = .unknown) -> ObservedTarget {
        ObservedTarget(frontmostPID: front,
                       fingerprint: TargetFingerprint(windowTitle: title, document: doc, region: region),
                       focus: focus, window: window)
    }

    private func run(ax: AXInsertResult = .unchanged,
                     fresh: ObservedTarget,
                     captured: TargetFingerprint = .empty,
                     verify: Bool = true,
                     axTrusted: Bool = true,
                     isElectron: Bool = false,
                     targetPID: pid_t? = 4242,
                     recorder: Recorder = Recorder()) -> (FinalDeliveryOutcome, Recorder) {
        let steps = FinalDeliverySteps(
            axInsert: { recorder.events.append("ax"); return ax },
            observeNow: { recorder.events.append("observe"); recorder.observations += 1; return fresh },
            copy: { recorder.events.append("copy") },
            paste: { method in
                recorder.events.append("paste:\(method.rawValue)")
                return recorder.pasteAvailable.contains(method)
            },
            log: { recorder.logs.append($0) })
        let outcome = FinalDelivery.run(isElectron: isElectron, targetPID: targetPID, captured: captured,
                                        verify: verify, axTrusted: axTrusted, steps: steps)
        return (outcome, recorder)
    }

    // MARK: - The reviewer's replay

    func testTargetLosingForegroundDuringTheSettleWaitIsHeldNotPasted() {
        // Real AX policy against an editor that drops the write; the user
        // switches to app 9999 during the settle wait.
        let recorder = Recorder()
        var front: pid_t = 4242
        let steps = FinalDeliverySteps(
            axInsert: {
                AXInsertPolicy.attempt("hello", isElectron: false, element: { DroppingElement() },
                                       sleep: { _ in front = 9999 })
            },
            observeNow: { self.observed(front: front) },
            copy: { recorder.events.append("copy") },
            paste: { recorder.events.append("paste:\($0.rawValue)"); return true },
            log: { recorder.logs.append($0) })

        let outcome = FinalDelivery.run(isElectron: false, targetPID: target, captured: .empty,
                                        verify: true, axTrusted: true, steps: steps)
        XCTAssertEqual(outcome, .held(.notFrontmost))
        XCTAssertTrue(recorder.events.isEmpty, "no clipboard write and no keystroke: \(recorder.events)")
        XCTAssertEqual(recorder.logs.count, 1)
        XCTAssertTrue(recorder.logs[0].contains("notFrontmost"))
        XCTAssertTrue(recorder.logs[0].contains("front=9999"))
        XCTAssertFalse(recorder.logs[0].contains("hello"), "no transcript text in the log")
    }

    // MARK: - Every guard rule applies to the fresh observation

    func testFreshEvidenceOfAMismatchHoldsBeforeTheClipboardIsTouched() {
        let was = TargetFingerprint(windowTitle: "A", document: "https://a.example/", region: .webContent)
        let cases: [(String, ObservedTarget, DeliveryHoldReason)] = [
            ("another app in front", observed(front: 9999), .notFrontmost),
            ("different window", observed(window: .mismatched), .wrongWindow),
            ("document changed", observed(doc: "https://b.example/", region: .webContent), .documentChanged),
            ("focus refuses text", observed(doc: "https://a.example/", focus: .refusesText, region: .webContent),
             .noTextFocus),
            ("focus moved to chrome", observed(doc: "https://a.example/", region: .chrome), .focusMovedRegion),
        ]
        for (name, fresh, reason) in cases {
            for ax in [AXInsertResult.unchanged, .unverifiable, .writeRefused] {
                let (outcome, rec) = run(ax: ax, fresh: fresh, captured: was)
                XCTAssertEqual(outcome, .held(reason), "\(name) after \(ax)")
                XCTAssertEqual(rec.events, ["ax", "observe"], "\(name): nothing copied or pasted")
            }
        }
    }

    func testTheAppGoneCaseStillHoldsEvenWithVerifyOff() {
        let (outcome, rec) = run(fresh: observed(), verify: false, targetPID: nil)
        XCTAssertEqual(outcome, .held(.appGone))
        XCTAssertEqual(rec.events, ["ax", "observe"])
    }

    func testVerifyOffKeepsItsMeaningAndStillPastes() {
        let was = TargetFingerprint(windowTitle: "A", document: "https://a.example/", region: .webContent)
        let fresh = observed(front: 9999, doc: "https://b.example/", focus: .refusesText,
                             window: .mismatched, region: .chrome)
        let (outcome, rec) = run(fresh: fresh, captured: was, verify: false)
        XCTAssertEqual(outcome, .pasted(.systemEventsKeystroke))
        XCTAssertEqual(rec.events, ["ax", "observe", "copy", "paste:systemEventsKeystroke"])
    }

    // MARK: - Nothing changed, or nothing known

    func testNoChangeControlPastesExactlyAsBefore() {
        let was = TargetFingerprint(windowTitle: "A", document: "https://a.example/", region: .webContent)
        let fresh = observed(doc: "https://a.example/", title: "A", window: .matched, region: .webContent)
        let (outcome, rec) = run(fresh: fresh, captured: was)
        XCTAssertEqual(outcome, .pasted(.systemEventsKeystroke))
        XCTAssertEqual(rec.events, ["ax", "observe", "copy", "paste:systemEventsKeystroke"])
        XCTAssertEqual(rec.observations, 1)
        XCTAssertTrue(rec.logs.isEmpty)
    }

    func testUnknownEvidenceNeverHolds() {
        let was = TargetFingerprint(windowTitle: "A", document: "https://a.example/", region: .webContent)
        // Nothing readable now: no frontmost app, no window/focus verdict, no
        // fingerprint. Absent evidence is not proof of a mismatch.
        let fresh = ObservedTarget(frontmostPID: nil, fingerprint: .empty, focus: .unknown, window: .unknown)
        let (outcome, rec) = run(fresh: fresh, captured: was)
        XCTAssertEqual(outcome, .pasted(.systemEventsKeystroke))
        XCTAssertEqual(rec.events, ["ax", "observe", "copy", "paste:systemEventsKeystroke"])

        // Nothing captured either.
        XCTAssertEqual(run(fresh: fresh, captured: .empty).0, .pasted(.systemEventsKeystroke))
    }

    // MARK: - When the re-check does and does not run

    func testAVerifiedInsertNeverObservesOrTouchesTheClipboard() {
        let (outcome, rec) = run(ax: .verified, fresh: observed(front: 9999))
        XCTAssertEqual(outcome, .insertedViaAX)
        XCTAssertEqual(rec.events, ["ax"])
    }

    func testSkippedAXStepsHadNoWaitSoTheFirstGuardStands() {
        for ax in [AXInsertResult.skippedElectron, .noFocusedElement, .skippedUnreadable, .notSettable] {
            XCTAssertFalse(ax.needsFreshGuardBeforePaste, "\(ax)")
            let (outcome, rec) = run(ax: ax, fresh: observed(front: 9999))
            XCTAssertEqual(outcome, .pasted(.systemEventsKeystroke), "\(ax)")
            XCTAssertEqual(rec.observations, 0, "\(ax)")
        }
        for ax in [AXInsertResult.unchanged, .unverifiable, .writeRefused] {
            XCTAssertTrue(ax.needsFreshGuardBeforePaste, "\(ax)")
        }
        XCTAssertFalse(AXInsertResult.verified.needsFreshGuardBeforePaste)
    }

    func testWithoutAXTrustThereIsNoAXStepAndNoRecheck() {
        let (outcome, rec) = run(fresh: observed(front: 9999), axTrusted: false)
        XCTAssertEqual(outcome, .pasted(.systemEventsKeystroke))
        XCTAssertEqual(rec.events, ["copy", "paste:systemEventsKeystroke"])
    }

    // MARK: - Paste order is unchanged

    func testElectronPastesCoreGraphicsFirstAndFallsThrough() {
        let rec = Recorder()
        rec.pasteAvailable = [.systemEventsMenu]
        let (outcome, _) = run(ax: .skippedElectron, fresh: observed(), isElectron: true, recorder: rec)
        XCTAssertEqual(outcome, .pasted(.systemEventsMenu))
        XCTAssertEqual(rec.events, ["ax", "copy", "paste:coreGraphics", "paste:systemEventsKeystroke",
                                    "paste:systemEventsMenu"])
    }

    func testNoPasteMethodAvailableLeavesTheTextCopied() {
        let rec = Recorder()
        rec.pasteAvailable = []
        let (outcome, _) = run(fresh: observed(), recorder: rec)
        XCTAssertEqual(outcome, .copiedOnly)
        XCTAssertEqual(rec.events, ["ax", "observe", "copy", "paste:systemEventsKeystroke",
                                    "paste:systemEventsMenu", "paste:coreGraphics"])
    }
}
