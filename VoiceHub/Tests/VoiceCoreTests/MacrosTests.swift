import Carbon
import XCTest
@testable import VoiceCore

/// Settings › Macros: two shortcuts per action, conflicts, persistence, and
/// F16 as the dictation default (owner, 2026-10-01).
final class MacrosTests: XCTestCase {
    private func key(_ code: Int, _ mods: Int = 0) -> HotkeyConfig {
        HotkeyConfig(keyCode: UInt32(code), modifiers: UInt32(mods))
    }

    private func freshDefaults() -> (UserDefaults, () -> Void) {
        let (defaults, suite) = ThrowawayDefaults.make("VoiceHub.MacrosTests")
        return (defaults, { ThrowawayDefaults.remove(suite) })
    }

    func testF16StartsDictationByDefaultAndNothingElseIsBound() {
        let bindings = MacroBindings.defaults
        XCTAssertEqual(bindings.shortcut(MacroSlot(.toggleDictation, 0)), .default)
        XCTAssertEqual(HotkeyConfig.default.display, "F16")
        for slot in MacroSlot.all where slot != MacroSlot(.toggleDictation, 0) {
            XCTAssertNil(bindings.shortcut(slot), "\(slot)")
        }
        XCTAssertEqual(MacroAction.allCases, [.toggleDictation, .readSelection, .pauseResume, .stopSpeech])
        XCTAssertEqual(MacroSlot.all.count, 8, "two slots per action")
    }

    func testHotKeyIDsAreUniqueNonZeroAndRoundTrip() {
        let ids = MacroSlot.all.map(\.hotKeyID)
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertFalse(ids.contains(0))
        for slot in MacroSlot.all { XCTAssertEqual(MacroSlot(hotKeyID: slot.hotKeyID), slot) }
        XCTAssertNil(MacroSlot(hotKeyID: 0))
        XCTAssertNil(MacroSlot(hotKeyID: 99))
    }

    func testSecondShortcutAndClearing() {
        var bindings = MacroBindings.defaults
        bindings.set(key(kVK_F13), for: MacroSlot(.toggleDictation, 1))
        XCTAssertEqual(bindings.primary(.toggleDictation), .default)
        bindings.set(nil, for: MacroSlot(.toggleDictation, 0))
        XCTAssertEqual(bindings.primary(.toggleDictation), key(kVK_F13), "the other slot still works")
        bindings.set(nil, for: MacroSlot(.toggleDictation, 1))
        XCTAssertNil(bindings.primary(.toggleDictation))
    }

    func testConflictsAreReportedOnBothSlotsAndRegisteredOnce() {
        var bindings = MacroBindings.defaults
        let shared = key(kVK_ANSI_S, optionKey | shiftKey)
        bindings.set(shared, for: MacroSlot(.readSelection, 0))
        bindings.set(shared, for: MacroSlot(.stopSpeech, 1))
        XCTAssertEqual(bindings.conflicts(for: MacroSlot(.readSelection, 0)), [MacroSlot(.stopSpeech, 1)])
        XCTAssertEqual(bindings.conflicts(for: MacroSlot(.stopSpeech, 1)), [MacroSlot(.readSelection, 0)])
        XCTAssertTrue(bindings.conflicts(for: MacroSlot(.toggleDictation, 0)).isEmpty)
        let live = bindings.registrable(whisperOn: true)
        XCTAssertEqual(live.map(\.slot), [MacroSlot(.toggleDictation, 0), MacroSlot(.readSelection, 0)],
                       "a shared shortcut is registered for its first slot only")
    }

    func testDictationShortcutsAreOffWhileWhisperIsOff() {
        var bindings = MacroBindings.defaults
        bindings.set(key(kVK_ANSI_P, controlKey | optionKey), for: MacroSlot(.pauseResume, 0))
        XCTAssertEqual(bindings.registrable(whisperOn: false).map(\.slot), [MacroSlot(.pauseResume, 0)])
        XCTAssertEqual(bindings.registrable(whisperOn: true).count, 2)
    }

    func testPlainTypingKeysAndStandardShortcutsAreRefused() {
        XCTAssertEqual(MacroBindings.problem(with: key(kVK_ANSI_A)), .needsModifier)
        XCTAssertEqual(MacroBindings.problem(with: key(kVK_ANSI_A, shiftKey)), .needsModifier, "⇧A types A")
        XCTAssertEqual(MacroBindings.problem(with: key(kVK_Space)), .needsModifier)
        XCTAssertEqual(MacroBindings.problem(with: key(kVK_ANSI_C, cmdKey)), .systemShortcut)
        XCTAssertEqual(MacroBindings.problem(with: key(kVK_ANSI_V, cmdKey)), .systemShortcut)
        XCTAssertEqual(MacroBindings.problem(with: key(kVK_ANSI_Z, cmdKey | shiftKey)), .systemShortcut)
        // Function keys (what most mouse-button utilities send) and real combos are fine.
        XCTAssertNil(MacroBindings.problem(with: .default))
        XCTAssertNil(MacroBindings.problem(with: key(kVK_F13)))
        XCTAssertNil(MacroBindings.problem(with: key(kVK_F18, shiftKey)))
        XCTAssertNil(MacroBindings.problem(with: key(kVK_ANSI_S, optionKey | shiftKey)))
        XCTAssertNil(MacroBindings.problem(with: key(kVK_ANSI_D, cmdKey | controlKey)))
    }

    func testBindingsPersistIncludingClearedSlots() {
        let (defaults, cleanup) = freshDefaults()
        defer { cleanup() }
        var bindings = MacroBindings.defaults
        bindings.set(nil, for: MacroSlot(.toggleDictation, 0))
        bindings.set(key(kVK_F14), for: MacroSlot(.toggleDictation, 1))
        bindings.set(key(kVK_ANSI_R, cmdKey | optionKey), for: MacroSlot(.readSelection, 0))
        bindings.save(to: defaults)
        let loaded = MacroBindings.load(from: defaults, legacyDictation: key(kVK_F19))
        XCTAssertEqual(loaded, bindings, "saved bindings win over the legacy key; a cleared F16 stays cleared")
    }

    func testFirstLaunchCarriesOverTheOldDictationKey() {
        let (defaults, cleanup) = freshDefaults()
        defer { cleanup() }
        let old = key(kVK_ANSI_D, optionKey)
        let migrated = MacroBindings.load(from: defaults, legacyDictation: old)
        XCTAssertEqual(migrated.shortcut(MacroSlot(.toggleDictation, 0)), old)
        XCTAssertEqual(MacroBindings.load(from: defaults, legacyDictation: nil), .defaults, "fresh install: F16")
    }

    func testRegistrationOutcomeNamesAnotherAppsShortcut() {
        XCTAssertTrue(MacroRegistration.failed(OSStatus(eventHotKeyExistsErr)).takenElsewhere)
        XCTAssertFalse(MacroRegistration.failed(-50).takenElsewhere)
        XCTAssertFalse(MacroRegistration.active.takenElsewhere)
    }
}
