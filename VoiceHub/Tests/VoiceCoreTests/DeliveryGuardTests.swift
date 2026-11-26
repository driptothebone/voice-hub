import XCTest
@testable import VoiceCore

/// The delivery guard decides whether a ready transcript may be pasted into its
/// captured target, or must be held for an explicit user "Insert". Its bias is
/// asymmetric on purpose: a wrong-target paste is unrecoverable (the text lands
/// somewhere the user didn't want, or is swallowed by a web page), while an
/// unnecessary hold costs one click. So it holds ONLY on positive proof of a
/// mismatch, and delivers whenever the evidence is merely absent.
final class DeliveryGuardTests: XCTestCase {

    private let pid: pid_t = 4242

    private func observed(front: pid_t? = 4242,
                          doc: String? = nil,
                          title: String? = nil,
                          focus: FocusVerdict = .acceptsText,
                          window: WindowVerdict = .unknown,
                          region: FocusRegion = .unknown) -> ObservedTarget {
        ObservedTarget(frontmostPID: front,
                       fingerprint: TargetFingerprint(windowTitle: title, document: doc, region: region),
                       focus: focus,
                       window: window)
    }

    // MARK: - Target identity

    func testHoldsWhenNoTargetWasCaptured() {
        let decision = DeliveryGuard.decide(targetPID: nil, captured: .empty, observed: observed())
        XCTAssertEqual(decision, .hold(.appGone))
    }

    func testHoldsWhenAnotherAppIsFrontmost() {
        // The activation was declined or lost a race. Pasting now would land the
        // transcript in an unrelated app — the exact failure this guard exists for.
        let decision = DeliveryGuard.decide(targetPID: pid, captured: .empty,
                                            observed: observed(front: 9999))
        XCTAssertEqual(decision, .hold(.notFrontmost))
    }

    func testDeliversWhenFrontmostIsUnreadable() {
        // Not being able to read the frontmost app is not evidence of a mismatch.
        let decision = DeliveryGuard.decide(targetPID: pid, captured: .empty,
                                            observed: observed(front: nil))
        XCTAssertEqual(decision, .deliver)
    }

    // MARK: - Window identity (two windows of one app share a PID)

    func testHoldsWhenADifferentWindowOfTheSameAppIsFocused() {
        let decision = DeliveryGuard.decide(targetPID: pid, captured: .empty,
                                            observed: observed(window: .mismatched))
        XCTAssertEqual(decision, .hold(.wrongWindow))
    }

    func testMatchedWindowDelivers() {
        let decision = DeliveryGuard.decide(targetPID: pid, captured: .empty,
                                            observed: observed(window: .matched))
        XCTAssertEqual(decision, .deliver)
    }

    func testUnknownWindowDeliversSoAppLevelTargetingStillWorks() {
        // No window captured (restart-recovered job) or an app AX can't inspect —
        // must keep behaving as it did before window targeting existed.
        let decision = DeliveryGuard.decide(targetPID: pid, captured: .empty,
                                            observed: observed(window: .unknown))
        XCTAssertEqual(decision, .deliver)
    }

    // MARK: - Document identity (the browser navigation case)

    func testHoldsWhenDocumentChanged() {
        let captured = TargetFingerprint(windowTitle: "Browser", document: "https://example.com/chat/a")
        let decision = DeliveryGuard.decide(targetPID: pid, captured: captured,
                                            observed: observed(doc: "https://example.com/chat/b"))
        XCTAssertEqual(decision, .hold(.documentChanged))
    }

    func testDeliversWhenDocumentIsUnchanged() {
        let url = "https://example.com/chat/a"
        let captured = TargetFingerprint(windowTitle: "Browser", document: url)
        let decision = DeliveryGuard.decide(targetPID: pid, captured: captured,
                                            observed: observed(doc: url))
        XCTAssertEqual(decision, .deliver)
    }

    func testMissingDocumentOnEitherSideNeverBlocks() {
        // Most native apps expose no AXDocument at all. A one-sided value must
        // never read as "it changed", or every such app would stop auto-inserting.
        let withDoc = TargetFingerprint(windowTitle: nil, document: "file:///tmp/x")
        XCTAssertEqual(DeliveryGuard.decide(targetPID: pid, captured: withDoc,
                                            observed: observed(doc: nil)), .deliver)
        XCTAssertEqual(DeliveryGuard.decide(targetPID: pid, captured: .empty,
                                            observed: observed(doc: "file:///tmp/x")), .deliver)
    }

    func testEmptyStringDocumentsAreTreatedAsAbsent() {
        let captured = TargetFingerprint(windowTitle: nil, document: "")
        XCTAssertEqual(DeliveryGuard.decide(targetPID: pid, captured: captured,
                                            observed: observed(doc: "https://example.com")), .deliver)
    }

    /// Regression guard for chat window titles that change unread counts on their
    /// own, with no user action, in
    /// under a second. Titles carry unread counts, dirty markers and clocks — so
    /// the title must never gate delivery. Only AXDocument does.
    func testTitleChangeAloneDoesNotBlockDelivery() {
        let captured = TargetFingerprint(windowTitle: "Chat – (20)", document: nil)
        let decision = DeliveryGuard.decide(
            targetPID: pid, captured: captured,
            observed: observed(doc: nil, title: "(1) Chat – (21)"))
        XCTAssertEqual(decision, .deliver)
    }

    // MARK: - Focus

    func testHoldsWhenFocusPositivelyRefusesText() {
        let decision = DeliveryGuard.decide(targetPID: pid, captured: .empty,
                                            observed: observed(focus: .refusesText))
        XCTAssertEqual(decision, .hold(.noTextFocus))
    }

    func testUnknownFocusStillDelivers() {
        // Apps that expose no usable Accessibility tree have always been delivered
        // to via the clipboard. "We couldn't tell" must not become a refusal.
        let decision = DeliveryGuard.decide(targetPID: pid, captured: .empty,
                                            observed: observed(focus: .unknown))
        XCTAssertEqual(decision, .deliver)
    }

    // MARK: - Precedence

    func testWrongAppIsReportedBeforeDocumentOrFocus() {
        // The most actionable/most severe cause should be the one surfaced.
        let captured = TargetFingerprint(windowTitle: nil, document: "https://a")
        let decision = DeliveryGuard.decide(
            targetPID: pid, captured: captured,
            observed: observed(front: 1, doc: "https://b", focus: .refusesText))
        XCTAssertEqual(decision, .hold(.notFrontmost))
    }

    // MARK: - Focus region (the browser address-bar trap)

    /// Measured in Safari: opening a page leaves focus in the address bar, which
    /// reports as a fully valid `AXTextField` ("smart search field") under an
    /// `AXToolbar`. The text-focus check approves it, so without the region
    /// comparison a transcript dictated into the page is pasted into the URL bar.
    func testHoldsWhenFocusMovedFromThePageToTheAddressBar() {
        let captured = TargetFingerprint(windowTitle: nil, document: "https://example.com",
                                         region: .webContent)
        let decision = DeliveryGuard.decide(
            targetPID: pid, captured: captured,
            observed: observed(doc: "https://example.com", focus: .acceptsText, region: .chrome))
        XCTAssertEqual(decision, .hold(.focusMovedRegion))
    }

    func testSameRegionDelivers() {
        let captured = TargetFingerprint(windowTitle: nil, document: nil, region: .webContent)
        let decision = DeliveryGuard.decide(targetPID: pid, captured: captured,
                                            observed: observed(region: .webContent))
        XCTAssertEqual(decision, .deliver)
    }

    func testUnknownRegionOnEitherSideNeverBlocks() {
        // Some browsers expose no focused element at all, so their region reads
        // `.unknown`. That must behave exactly as before — deliver.
        let captured = TargetFingerprint(windowTitle: nil, document: nil, region: .webContent)
        XCTAssertEqual(DeliveryGuard.decide(targetPID: pid, captured: captured,
                                            observed: observed(region: .unknown)), .deliver)
        XCTAssertEqual(DeliveryGuard.decide(targetPID: pid, captured: .empty,
                                            observed: observed(region: .chrome)), .deliver)
    }

    func testOrdinaryNativeAppsAreUnaffectedByTheRegionRule() {
        // Non-browser apps report `.other` on both sides and must keep delivering.
        let captured = TargetFingerprint(windowTitle: nil, document: nil, region: .other)
        let decision = DeliveryGuard.decide(targetPID: pid, captured: captured,
                                            observed: observed(region: .other))
        XCTAssertEqual(decision, .deliver)
    }

    // MARK: - The escape hatch (Settings → "Verify before inserting" off)

    func testVerificationOffDeliversDespiteEveryMismatch() {
        // Opting out restores the always-paste behavior, so a user whose
        // app we misjudge is never stranded on the Insert button.
        let captured = TargetFingerprint(windowTitle: "a", document: "https://a")
        let decision = DeliveryGuard.decide(
            targetPID: pid, captured: captured,
            observed: observed(front: 777, doc: "https://b", focus: .refusesText,
                               window: .mismatched, region: .chrome),
            verify: false)
        XCTAssertEqual(decision, .deliver)
    }

    func testVerificationOffStillHoldsWhenThereIsNoTargetAtAll() {
        // Not a heuristic: with no captured target there is nowhere to paste, so
        // this one check survives the opt-out.
        let decision = DeliveryGuard.decide(targetPID: nil, captured: .empty,
                                            observed: observed(), verify: false)
        XCTAssertEqual(decision, .hold(.appGone))
    }

    // MARK: - User-facing reasons

    func testEveryHoldReasonProducesANonEmptyLocalizedString() {
        for reason in [DeliveryHoldReason.appGone, .notFrontmost, .wrongWindow,
                       .documentChanged, .noTextFocus, .focusMovedRegion] {
            let text = reason.localized(target: "Brave Browser")
            XCTAssertFalse(text.isEmpty, "\(reason.rawValue) produced an empty reason")
            XCTAssertFalse(text.contains("%@"), "\(reason.rawValue) left an unsubstituted placeholder")
        }
    }
}
