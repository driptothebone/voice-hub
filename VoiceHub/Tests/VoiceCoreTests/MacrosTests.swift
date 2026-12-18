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

    // MARK: - Special keys (#6)

    func testMappingFunctionKeysAreTheCarbonFKeys() {
        let carbon = [kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20].map(UInt32.init)
        XCTAssertEqual(MappingFunctionKey.allCases.map(\.carbonKeyCode), carbon)
        XCTAssertEqual(HotkeyConfig.special(.mic, keyCode: UInt32(kVK_F18)).display, "Mic key", "the slot never shows F18")
        XCTAssertEqual(HotkeyConfig.special(.doNotDisturb).display, "Do Not Disturb key")
        XCTAssertEqual(HotkeyConfig.special(.spotlight).display, "Spotlight key")
    }

    func testASpecialKeyIsTheSameShortcutWhicheverFKeyIsBehindIt() {
        let a = HotkeyConfig.special(.mic, keyCode: UInt32(kVK_F18))
        let b = HotkeyConfig.special(.mic, keyCode: UInt32(kVK_F20))
        XCTAssertEqual(a, b)
        XCTAssertEqual(Set([a, b]).count, 1)
        XCTAssertNotEqual(a, key(kVK_F18), "not the plain F-key")
        XCTAssertNotEqual(a, HotkeyConfig.special(.spotlight, keyCode: UInt32(kVK_F18)))

        var bindings = MacroBindings.defaults
        bindings.set(a, for: MacroSlot(.readSelection, 0))
        bindings.set(b, for: MacroSlot(.stopSpeech, 1))
        XCTAssertEqual(bindings.conflicts(for: MacroSlot(.readSelection, 0)), [MacroSlot(.stopSpeech, 1)])
        XCTAssertEqual(bindings.slot(holding: .mic, except: MacroSlot(.readSelection, 0)), MacroSlot(.stopSpeech, 1))
        XCTAssertNil(bindings.slot(holding: .spotlight, except: MacroSlot(.readSelection, 0)))
    }

    func testSpecialKeysRegisterAsTheirMappedFKeyOnly() {
        var bindings = MacroBindings.defaults
        bindings.set(.special(.mic), for: MacroSlot(.toggleDictation, 1))
        bindings.set(.special(.spotlight), for: MacroSlot(.readSelection, 0))
        bindings.set(key(kVK_F18, shiftKey), for: MacroSlot(.stopSpeech, 0))
        XCTAssertEqual(bindings.specialKeys, [.mic, .spotlight])
        XCTAssertEqual(bindings.ordinaryKeyCodes, [UInt32(kVK_F16), UInt32(kVK_F18)], "special keys are not ordinary key codes")
        XCTAssertEqual(bindings.slot(usingKeyCode: UInt32(kVK_F18)), MacroSlot(.stopSpeech, 0))

        // Not mapped (yet): never registered, so nothing fires on the F-key alone.
        XCTAssertEqual(bindings.registrable(whisperOn: true).map(\.slot),
                       [MacroSlot(.toggleDictation, 0), MacroSlot(.stopSpeech, 0)])
        let live = bindings.registrable(whisperOn: true, specialKeyCodes: [.mic: UInt32(kVK_F20)])
        XCTAssertEqual(live.map(\.slot), [MacroSlot(.toggleDictation, 0), MacroSlot(.toggleDictation, 1), MacroSlot(.stopSpeech, 0)])
        XCTAssertEqual(live[1].shortcut.keyCode, UInt32(kVK_F20))
        XCTAssertEqual(live[1].shortcut.modifiers, 0)
        XCTAssertEqual(bindings.registrable(whisperOn: false, specialKeyCodes: [.mic: UInt32(kVK_F20)]).map(\.slot),
                       [MacroSlot(.stopSpeech, 0)], "a dictation special key is off while Whisper is off")
    }

    func testSpecialKeysPersistWithTheirFKeyAndOrdinaryShortcutsSaveAsBefore() throws {
        let (defaults, cleanup) = freshDefaults()
        defer { cleanup() }
        var bindings = MacroBindings.defaults
        bindings.set(.special(.doNotDisturb), for: MacroSlot(.pauseResume, 0))
        bindings = bindings.withSpecialKeyCodes([.doNotDisturb: UInt32(kVK_F19)])
        bindings.save(to: defaults)
        let loaded = MacroBindings.load(from: defaults, legacyDictation: nil)
        XCTAssertEqual(loaded, bindings)
        XCTAssertEqual(loaded.shortcut(MacroSlot(.pauseResume, 0))?.special, .doNotDisturb)
        XCTAssertEqual(loaded.shortcut(MacroSlot(.pauseResume, 0))?.keyCode, UInt32(kVK_F19))

        let data = try XCTUnwrap(defaults.data(forKey: MacroBindings.defaultsKey))
        let stored = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [Any]])
        let dictation = try XCTUnwrap(stored["toggleDictation"]?.first as? [String: Any])
        XCTAssertEqual(Set(dictation.keys), ["keyCode", "modifiers"], "an ordinary shortcut is saved as before")
        let pause = try XCTUnwrap(stored["pauseResume"]?.first as? [String: Any])
        XCTAssertEqual(pause["special"] as? String, "dnd")
        XCTAssertEqual((pause["keyCode"] as? NSNumber)?.intValue, kVK_F19,
                       "an older build reading it sees a function key, never a typing key")
    }

    func testSavedShortcutsFromBeforeSpecialKeysStillLoad() {
        let (defaults, cleanup) = freshDefaults()
        defer { cleanup() }
        let old = #"{"toggleDictation":[{"keyCode":106,"modifiers":0},null],"stopSpeech":[{"keyCode":1,"modifiers":2304},null]}"#
        defaults.set(Data(old.utf8), forKey: MacroBindings.defaultsKey)
        let loaded = MacroBindings.load(from: defaults, legacyDictation: nil)
        XCTAssertEqual(loaded.shortcut(MacroSlot(.toggleDictation, 0)), .default)
        XCTAssertEqual(loaded.shortcut(MacroSlot(.stopSpeech, 0)), key(kVK_ANSI_S, cmdKey | optionKey))
        XCTAssertTrue(loaded.specialKeys.isEmpty)
    }

    func testAnUnknownSpecialKeyStaysItsFunctionKey() {
        let (defaults, cleanup) = freshDefaults()
        defer { cleanup() }
        let later = #"{"readSelection":[{"keyCode":90,"modifiers":0,"special":"brightness"},null]}"#
        defaults.set(Data(later.utf8), forKey: MacroBindings.defaultsKey)
        let loaded = MacroBindings.load(from: defaults, legacyDictation: nil)
        XCTAssertEqual(loaded.shortcut(MacroSlot(.readSelection, 0)), key(kVK_F20))
    }

    func testAnUnmappableSpecialKeyReportsAsFailed() {
        XCTAssertEqual(SettingsRegistry.registrationStatus(.specialKeyUnavailable(.noFreeKey)), "failed")
        XCTAssertFalse(MacroRegistration.specialKeyUnavailable(.unavailable).takenElsewhere)
    }

    /// Review 1, finding 1: the recorder records the key pressed. An F13–F20
    /// press may be a special key remapped by hand, a real F-key or a mouse
    /// button sending it; it is always that F-key, never a special key.
    func testAKeyPressRecordsTheKeyPressedNeverASpecialKey() {
        for code in [kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20] {
            let press = MacroBindings.keyPress(keyCode: UInt32(code), modifiers: 0)
            XCTAssertEqual(press, .record(key(code)))
            if case .record(let shortcut) = press { XCTAssertNil(shortcut.special, "key code \(code)") }
        }
        XCTAssertEqual(MacroBindings.keyPress(keyCode: UInt32(kVK_ANSI_D), modifiers: UInt32(cmdKey | shiftKey)),
                       .record(key(kVK_ANSI_D, cmdKey | shiftKey)))
        XCTAssertEqual(MacroBindings.keyPress(keyCode: UInt32(kVK_ANSI_A), modifiers: 0), .keepListening(.needsModifier))
        XCTAssertEqual(MacroBindings.keyPress(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(cmdKey)),
                       .keepListening(.systemShortcut))
    }

    /// The review's scenario end to end: the Mic → F18 workaround is in
    /// place and a mouse button sending F18 is recorded in an ordinary slot.
    /// It stays F18 (registered, saved, never moved to F20 when the
    /// workaround is gone). Mic key is only chosen in the picker, and then the
    /// usual refusal names the slot using F18; choosing it in that same slot
    /// reuses the workaround's F18.
    func testF18RecordedNextToTheMicWorkaroundStaysF18() throws {
        let (defaults, cleanup) = freshDefaults()
        defer { cleanup() }
        let slot = MacroSlot(.readSelection, 0)
        guard case .record(let pressed) = MacroBindings.keyPress(keyCode: UInt32(kVK_F18), modifiers: 0) else {
            return XCTFail("F18 is a usable shortcut")
        }
        var bindings = MacroBindings.defaults
        bindings.set(pressed, for: slot)
        XCTAssertEqual(bindings.specialKeys, [])
        XCTAssertEqual(bindings.shortcut(slot), key(kVK_F18))

        let workaround = KeyMappingEntry(src: SpecialKey.mic.hidUsage, dst: MappingFunctionKey.f18.hidUsage)
        for current: [KeyMappingEntry] in [[workaround], []] {
            let plan = SpecialKeyMapper.plan(wanted: bindings.specialKeys, current: [1: current], owned: [:],
                                             busyKeyCodes: bindings.ordinaryKeyCodes)
            XCTAssertEqual(plan, SpecialKeyMappingPlan(), "nothing to map, nothing written")
            let live = bindings.withSpecialKeyCodes(plan.keys.mapValues(\.carbonKeyCode))
            XCTAssertEqual(live.registrable(whisperOn: true).first { $0.slot == slot }?.shortcut, key(kVK_F18))
        }
        bindings.save(to: defaults)
        let loaded = MacroBindings.load(from: defaults, legacyDictation: nil)
        XCTAssertEqual(loaded.shortcut(slot), key(kVK_F18))
        XCTAssertNil(loaded.shortcut(slot)?.special)

        let withWorkaround: (MacroBindings) -> SpecialKeyMappingPlan? = { candidate in
            SpecialKeyMapper.plan(wanted: candidate.specialKeys, current: [1: [workaround]], owned: [:],
                                  busyKeyCodes: candidate.ordinaryKeyCodes)
        }
        XCTAssertEqual(bindings.specialKeyRefusal(.special(.mic), for: MacroSlot(.stopSpeech, 0), plan: withWorkaround)?.english,
                       "Mic key already sends F18 on this Mac, and Read selected text aloud uses that key.")
        XCTAssertNil(bindings.specialKeyRefusal(.special(.mic), for: slot, plan: withWorkaround),
                     "chosen in the F18 slot itself, it replaces F18")
        var chosen = bindings
        chosen.set(.special(.mic), for: slot)
        XCTAssertEqual(withWorkaround(chosen)?.keys, [.mic: .f18], "the workaround's F18 is reused")
        XCTAssertEqual(withWorkaround(chosen)?.changes, [:], "no second entry")
    }

    /// A special key's saved F-key is what a restart maps it to again, so it
    /// keeps sending the same key every boot (the owner's login item writes
    /// Mic → F18 for the whole Mac at login).
    func testASpecialKeyRemembersItsFKeyAcrossARestart() throws {
        let (defaults, cleanup) = freshDefaults()
        defer { cleanup() }
        var bindings = MacroBindings.defaults
        bindings.set(.special(.mic), for: MacroSlot(.readSelection, 0))
        bindings.set(key(kVK_F17), for: MacroSlot(.stopSpeech, 0))
        XCTAssertEqual(bindings.specialKeyLastKeys, [.mic: .f20], "not mapped yet: the first key tried")

        let workaround = KeyMappingEntry(src: SpecialKey.mic.hidUsage, dst: MappingFunctionKey.f18.hidUsage)
        let reused = SpecialKeyMapper.plan(wanted: bindings.specialKeys, current: [1: [workaround]], owned: [:],
                                           busyKeyCodes: bindings.ordinaryKeyCodes, lastKeys: bindings.specialKeyLastKeys)
        XCTAssertEqual(reused.keys, [.mic: .f18])
        bindings.withSpecialKeyCodes(reused.keys.mapValues(\.carbonKeyCode)).save(to: defaults)

        let relaunched = MacroBindings.load(from: defaults, legacyDictation: nil)
        XCTAssertEqual(relaunched.specialKeyLastKeys, [.mic: .f18], "ordinary F17 is not listed")
        let afterRestart = SpecialKeyMapper.plan(wanted: relaunched.specialKeys, current: [1: []], owned: [:],
                                                 busyKeyCodes: relaunched.ordinaryKeyCodes,
                                                 lastKeys: relaunched.specialKeyLastKeys)
        XCTAssertEqual(afterRestart.keys, [.mic: .f18], "the mapping is gone after a restart; the F-key is not")
    }

    func testASpecialKeyIsRefusedLikeOtherConflictsOrWhenItCannotBeMapped() {
        var bindings = MacroBindings.defaults
        bindings.set(.special(.mic), for: MacroSlot(.stopSpeech, 0))
        let readSelection = MacroSlot(.readSelection, 0)
        let nothing: (MacroBindings) -> SpecialKeyMappingPlan? = { _ in nil }

        XCTAssertEqual(bindings.specialKeyRefusal(.special(.mic), for: readSelection, plan: nothing)?.english,
                       "Mic key is also used by Stop speech.")
        XCTAssertEqual(bindings.specialKeyRefusal(.special(.mic), for: readSelection, plan: nothing)?.format,
                       "%@ is also used by %@.", "the wording of every other macro conflict")
        XCTAssertNil(bindings.specialKeyRefusal(.special(.mic), for: MacroSlot(.stopSpeech, 0), plan: nothing),
                     "the slot that already holds it")
        XCTAssertNil(bindings.specialKeyRefusal(key(kVK_F20), for: readSelection, plan: nothing), "ordinary keys keep their rules")
        XCTAssertNil(bindings.specialKeyRefusal(nil, for: readSelection, plan: nothing))

        // The hidutil workaround already sends the Spotlight key to F16, and
        // dictation uses F16: the mapping is never changed, so it is refused.
        let workaround = KeyMappingEntry(src: SpecialKey.spotlight.hidUsage, dst: MappingFunctionKey.f16.hidUsage)
        var planned: MacroBindings?
        let refusal = bindings.specialKeyRefusal(.special(.spotlight), for: readSelection) { candidate in
            planned = candidate
            return SpecialKeyMapper.plan(wanted: candidate.specialKeys, current: [1: [workaround]], owned: [:],
                                         busyKeyCodes: candidate.ordinaryKeyCodes)
        }
        XCTAssertEqual(refusal?.english, "Spotlight key already sends F16 on this Mac, and Start/stop dictation uses that key.")
        XCTAssertEqual(planned?.specialKeys, [.spotlight, .mic], "previewed with the new key in place")
        XCTAssertNil(bindings.specialKeyRefusal(.special(.spotlight), for: readSelection) { candidate in
            SpecialKeyMapper.plan(wanted: candidate.specialKeys, current: [1: []], owned: [:], busyKeyCodes: candidate.ordinaryKeyCodes)
        }, "a free F-key: accepted")

        // #19: the issue's case through the same preview Settings and the
        // CLI use. Keyboard 2 sends F19 → F18, so the workaround's F18 is
        // not reused for the Mic key.
        let micToF18 = KeyMappingEntry(src: SpecialKey.mic.hidUsage, dst: MappingFunctionKey.f18.hidUsage)
        let f19ToF18 = KeyMappingEntry(src: MappingFunctionKey.f19.hidUsage, dst: MappingFunctionKey.f18.hidUsage)
        XCTAssertEqual(MacroBindings.defaults.specialKeyRefusal(.special(.mic), for: readSelection) { candidate in
            SpecialKeyMapper.plan(wanted: candidate.specialKeys, current: [1: [micToF18], 2: [f19ToF18]], owned: [:],
                                  busyKeyCodes: candidate.ordinaryKeyCodes)
        }?.english, "Mic key already sends F18 on this Mac, and another key mapping sends that key too.")
    }

    /// #19: a special key taken out of a slot (cleared or replaced) while a
    /// keyboard kept its mapping is noted on that slot, and only while the
    /// plan still says it is mapped.
    func testASpecialKeyClearedWhileAKeyboardKeptItsMappingIsNotedOnItsSlot() {
        let stopSpeech = MacroSlot(.stopSpeech, 0)
        let pauseResume = MacroSlot(.pauseResume, 1)
        var before = MacroBindings.defaults
        before.set(.special(.mic), for: stopSpeech)
        before.set(.special(.spotlight), for: pauseResume)

        var cleared = before
        cleared.set(nil, for: stopSpeech)
        XCTAssertEqual(cleared.specialKeysLeftMapped([:], before: before, stillMapped: [.mic]), [.mic: stopSpeech])
        XCTAssertEqual(cleared.specialKeysLeftMapped([:], before: before, stillMapped: []), [:], "removed everywhere")

        var replaced = before
        replaced.set(key(kVK_F20), for: pauseResume)
        XCTAssertEqual(replaced.specialKeysLeftMapped([:], before: before, stillMapped: [.spotlight]), [.spotlight: pauseResume],
                       "replaced by an ordinary shortcut")

        // A later change (or a keyboard plugged in or out) keeps the note
        // while the key is still mapped and drops it once it is not.
        let noted: [SpecialKey: MacroSlot] = [.mic: stopSpeech]
        XCTAssertEqual(cleared.specialKeysLeftMapped(noted, before: cleared, stillMapped: [.mic]), noted)
        XCTAssertEqual(cleared.specialKeysLeftMapped(noted, before: cleared, stillMapped: []), [:])
        XCTAssertEqual(before.specialKeysLeftMapped([:], before: before, stillMapped: []), [:], "nothing changed")
    }
}
