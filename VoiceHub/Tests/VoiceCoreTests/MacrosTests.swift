import AppKit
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

    /// The recording targets (#6, review 3) are the Carbon key codes macOS
    /// gives those keyboard usages, and the recorder refuses each of them
    /// pressed alone: no press that could be recorded before is taken for a
    /// special key.
    func testRecordingTargetsAreTheCarbonKeysTheRecorderRefusesAlone() {
        XCTAssertEqual(SpecialKey.mic.recordingTarget.carbonKeyCode, UInt32(kVK_JIS_KeypadComma))
        XCTAssertEqual(SpecialKey.doNotDisturb.recordingTarget.carbonKeyCode, UInt32(kVK_JIS_Underscore))
        XCTAssertEqual(SpecialKey.spotlight.recordingTarget.carbonKeyCode, UInt32(kVK_JIS_Yen))
        for target in RecordingTargetKey.allCases {
            for mods in [0, shiftKey] {
                XCTAssertEqual(MacroBindings.problem(with: key(Int(target.carbonKeyCode), mods)), .needsModifier)
                XCTAssertEqual(MacroBindings.keyPress(keyCode: target.carbonKeyCode, modifiers: UInt32(mods)),
                               .keepListening(.needsModifier), "not mapped for this recording: refused as before")
            }
        }
    }

    /// While a slot records, Voice Hub sends each special key to its
    /// recording target; an unmodified press of that target records the
    /// special key (without the target's key code). With ⌘, ⌥, ⌃ or ⇧ it is
    /// refused (#33): saved as the target, the chord would never fire once
    /// recording ends. From a Japanese (JIS) keyboard, which has keys of its
    /// own on the targets, a press is never the special key: alone it is
    /// refused, pointing at the Special key menu, and with ⌘, ⌥ or ⌃ it is
    /// the ordinary shortcut it always was.
    func testPressingASpecialKeyWhileRecordingRecordsIt() {
        let listening = SpecialKeyMapper.plan(wanted: [], current: [1: []], owned: [:], busyKeyCodes: [],
                                              recording: true).recordableKeyCodes
        for special in SpecialKey.allCases {
            let code = special.recordingTarget.carbonKeyCode
            guard case .record(let pressed) = MacroBindings.keyPress(keyCode: code, modifiers: 0, listening: listening) else {
                return XCTFail("\(special) records")
            }
            XCTAssertEqual(pressed.special, special)
            XCTAssertEqual(pressed.modifiers, 0)
            XCTAssertNotEqual(pressed.keyCode, code, "the recording target is never saved as its key")
            XCTAssertNotNil(MappingFunctionKey(carbonKeyCode: pressed.keyCode), "an older build sees a function key")

            for mods in [cmdKey, optionKey, controlKey, shiftKey, cmdKey | shiftKey] {
                XCTAssertEqual(MacroBindings.keyPress(keyCode: code, modifiers: UInt32(mods), listening: listening),
                               .refused(.withModifiers(shown: special.titleKey)),
                               "\(special) with modifiers \(mods): refused, never saved as its recording target")
            }

            // The same key codes from a JIS keyboard: ¥, ろ or keypad comma.
            XCTAssertEqual(MacroBindings.keyPress(keyCode: code, modifiers: 0, listening: listening, fromJISKeyboard: true),
                           .refused(.chooseOnJISKeyboard))
            for mods in [cmdKey, optionKey, controlKey, cmdKey | shiftKey] {
                XCTAssertEqual(MacroBindings.keyPress(keyCode: code, modifiers: UInt32(mods), listening: listening,
                                                      fromJISKeyboard: true),
                               .record(key(Int(code), mods)), "JIS key with modifiers \(mods): an ordinary shortcut")
            }
            XCTAssertEqual(MacroBindings.keyPress(keyCode: code, modifiers: UInt32(shiftKey), listening: listening,
                                                  fromJISKeyboard: true),
                           .keepListening(.needsModifier))
        }
        // A target is only taken for the key Voice Hub sent to it.
        XCTAssertEqual(MacroBindings.keyPress(keyCode: UInt32(kVK_JIS_Yen), modifiers: 0, listening: [UInt32(kVK_JIS_Yen): .mic]),
                       .keepListening(.needsModifier))
        XCTAssertEqual(MacroBindings.keyPress(keyCode: UInt32(kVK_ANSI_A), modifiers: 0, listening: listening),
                       .keepListening(.needsModifier))
    }

    /// Review 3, blocking 1: an F1–F20 press while recording records exactly
    /// that F-key, always: including the F-keys assigned special keys sit
    /// on, and whatever the recorder was told to listen for.
    func testAnFKeyPressWhileRecordingAlwaysRecordsThatFKey() {
        let fKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
                     kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
        // Mic assigned on F20, Do Not Disturb on F19, Spotlight unassigned.
        let mine: [KeyMappingEntry] = [.ours(SpecialKey.mic.hidUsage, MappingFunctionKey.f20.hidUsage),
                                       .ours(SpecialKey.doNotDisturb.hidUsage, MappingFunctionKey.f19.hidUsage)]
        let recording = SpecialKeyMapper.plan(wanted: [.mic, .doNotDisturb], current: [1: mine], owned: [1: mine],
                                              busyKeyCodes: [], recording: true)
        XCTAssertEqual(recording.keys, [.mic: .f20, .doNotDisturb: .f19])
        let everyFKey = Dictionary(uniqueKeysWithValues: fKeys.map { (UInt32($0), SpecialKey.doNotDisturb) })
        for listening in [recording.recordableKeyCodes, everyFKey] {
            for code in fKeys {
                XCTAssertEqual(MacroBindings.keyPress(keyCode: UInt32(code), modifiers: 0, listening: listening),
                               .record(key(code)), "key code \(code)")
            }
        }
    }

    /// Review 3, blocking 1, end to end: nothing special assigned, no remap
    /// of the user's own. Click Add, press a mouse button set to send F19
    /// while every special key is sent to its recording target. F19 is
    /// saved, reloaded as F19, and registered as F19 once recording ends.
    func testAMouseButtonSendingF19IsRecordedAsF19ThroughSaveAndReload() {
        let (defaults, cleanup) = freshDefaults()
        defer { cleanup() }
        let slot = MacroSlot(.readSelection, 0)
        var bindings = MacroBindings.defaults
        let recording = SpecialKeyMapper.plan(wanted: bindings.specialKeys, current: [1: []], owned: [:],
                                              busyKeyCodes: bindings.ordinaryKeyCodes, recording: true)
        XCTAssertEqual(recording.recordable, Set(SpecialKey.allCases))
        guard case .record(let pressed) = MacroBindings.keyPress(keyCode: UInt32(kVK_F19), modifiers: 0,
                                                                 listening: recording.recordableKeyCodes) else {
            return XCTFail("F19 is a usable shortcut")
        }
        XCTAssertEqual(pressed, key(kVK_F19))
        XCTAssertNil(pressed.special)
        bindings.set(pressed, for: slot)
        bindings.save(to: defaults)

        let loaded = MacroBindings.load(from: defaults, legacyDictation: nil)
        XCTAssertEqual(loaded.shortcut(slot), key(kVK_F19))
        XCTAssertNil(loaded.shortcut(slot)?.special)
        let ended = SpecialKeyMapper.plan(wanted: loaded.specialKeys, current: [1: []], owned: [:],
                                          busyKeyCodes: loaded.ordinaryKeyCodes)
        XCTAssertEqual(ended, SpecialKeyMappingPlan(), "nothing to map after recording")
        let live = loaded.withSpecialKeyCodes(ended.keys.mapValues(\.carbonKeyCode))
        XCTAssertEqual(live.registrable(whisperOn: true).first { $0.slot == slot }?.shortcut, key(kVK_F19))
    }

    /// An assigned special key pressed while another slot records is
    /// recognised, refused with the usual conflict wording, and keeps the
    /// F-key saved in its shortcut. Pressed while its own slot records, it
    /// is kept.
    func testAnAssignedKeyPressedWhileRecordingAnotherSlotIsRefusedAndKeepsItsFKey() {
        let stopSpeech = MacroSlot(.stopSpeech, 0)
        var bindings = MacroBindings.defaults
        bindings.set(.special(.mic), for: stopSpeech)
        bindings = bindings.withSpecialKeyCodes([.mic: MappingFunctionKey.f19.carbonKeyCode])
        let before = [KeyMappingEntry.ours(SpecialKey.mic.hidUsage, MappingFunctionKey.f19.hidUsage)]

        // Recording starts: the Mic key's entry now sends its target.
        let recording = SpecialKeyMapper.plan(wanted: bindings.specialKeys, current: [1: before], owned: [1: before],
                                              busyKeyCodes: bindings.ordinaryKeyCodes, recording: true)
        XCTAssertEqual(recording.keys, [.mic: .f19])
        XCTAssertEqual(recording.changes[1]?.remove, before)
        bindings = bindings.withSpecialKeyCodes(recording.keys.mapValues(\.carbonKeyCode))
        XCTAssertEqual(bindings.shortcut(stopSpeech)?.keyCode, MappingFunctionKey.f19.carbonKeyCode)

        let press = MacroBindings.keyPress(keyCode: UInt32(kVK_JIS_KeypadComma), modifiers: 0,
                                           listening: recording.recordableKeyCodes)
        guard case .record(let pressed) = press else { return XCTFail("the Mic key is recognised") }
        XCTAssertEqual(pressed.special, .mic)
        XCTAssertEqual(bindings.specialKeyRefusal(pressed, for: MacroSlot(.readSelection, 0), plan: { _ in nil })?.english,
                       "Mic key is also used by Stop speech.")
        XCTAssertNil(bindings.specialKeyRefusal(pressed, for: stopSpeech, plan: { _ in nil }), "its own slot: kept")

        // Planned again while recording (its entry sends the target now):
        // the F-key Voice Hub reserved for it stays its own.
        let during = [KeyMappingEntry.ours(SpecialKey.mic.hidUsage, SpecialKey.mic.recordingTarget.hidUsage)]
        let again = SpecialKeyMapper.plan(wanted: bindings.specialKeys, current: [1: during], owned: [1: during],
                                          busyKeyCodes: bindings.ordinaryKeyCodes, reserved: [.mic: .f19], recording: true)
        XCTAssertEqual(again.keys, [.mic: .f19])
        XCTAssertEqual(bindings.withSpecialKeyCodes(again.keys.mapValues(\.carbonKeyCode)).shortcut(stopSpeech)?.keyCode,
                       MappingFunctionKey.f19.carbonKeyCode, "never a recording target")
    }

    /// Review 3, follow-up 2: a key a keyboard kept the recording mapping
    /// of, with no slot it left, is reported under Macros; one that left a
    /// slot is reported on that slot instead.
    func testAKeptMappingWithNoSlotIsReportedUnderMacros() {
        XCTAssertEqual(MacroBindings.specialKeysKeptMapped([.doNotDisturb], leftMapped: [:]), [.doNotDisturb])
        XCTAssertEqual(MacroBindings.specialKeysKeptMapped([.mic, .doNotDisturb], leftMapped: [.mic: MacroSlot(.stopSpeech, 0)]),
                       [.doNotDisturb])
        XCTAssertEqual(MacroBindings.specialKeysKeptMapped([], leftMapped: [:]), [], "cleared once a plan takes it out")
    }

    /// The review's scenario end to end: the Mic → F18 workaround is in
    /// place and a mouse button sending F18 is recorded in an ordinary slot.
    /// It stays F18 (registered, saved, never moved to F20 when the
    /// workaround is gone). Mic key is only chosen in the picker, and then the
    /// usual refusal names the slot using F18; choosing it in that same slot
    /// reuses the workaround's F18.
    /// Review 4 of #15: a recording belongs to the window its slot was
    /// clicked in. Voice Hub stays the active app when that window is
    /// minimized, closes, or gives the keyboard to the menu-bar popover, so
    /// each of those ends the recording (and with it the recording mappings),
    /// and a key press in another window is never taken for the slot.
    @MainActor
    func testARecordingEndsWhenItsWindowLosesTheKeyboardIsMinimizedOrCloses() {
        func window() -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled],
                                  backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            return window
        }
        let settings = window(), popover = window()
        for name in [NSWindow.didResignKeyNotification, NSWindow.didMiniaturizeNotification, NSWindow.willCloseNotification] {
            var lost = 0
            let observers = VoiceAppState.observeCaptureWindow(settings) { lost += 1 }
            XCTAssertEqual(observers.count, 3)
            NotificationCenter.default.post(name: name, object: popover)
            XCTAssertEqual(lost, 0, "\(name.rawValue): another window's is not this recording's")
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: settings)
            XCTAssertEqual(lost, 0)
            NotificationCenter.default.post(name: name, object: settings)
            XCTAssertEqual(lost, 1, "\(name.rawValue) ends the recording")
            for observer in observers { observer.center.removeObserver(observer.token) }
            NotificationCenter.default.post(name: name, object: settings)
            XCTAssertEqual(lost, 1, "removed with the recording")
        }
        // No window known: any window losing the keyboard ends it.
        var lost = 0
        let observers = VoiceAppState.observeCaptureWindow(nil) { lost += 1 }
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: popover)
        XCTAssertEqual(lost, 1)
        for observer in observers { observer.center.removeObserver(observer.token) }

        XCTAssertTrue(VoiceAppState.captureTakes(keyPressIn: settings, recordingIn: settings))
        XCTAssertFalse(VoiceAppState.captureTakes(keyPressIn: popover, recordingIn: settings), "typed in the popover")
        XCTAssertFalse(VoiceAppState.captureTakes(keyPressIn: nil, recordingIn: settings), "no window: not the slot's")
        XCTAssertTrue(VoiceAppState.captureTakes(keyPressIn: popover, recordingIn: nil))
    }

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
        XCTAssertEqual(cleared.specialKeysLeftMapped([:], before: before, stillMapped: [.mic], mapped: []), [.mic: stopSpeech])
        XCTAssertEqual(cleared.specialKeysLeftMapped([:], before: before, stillMapped: [], mapped: []), [:], "removed everywhere")

        var replaced = before
        replaced.set(key(kVK_F20), for: pauseResume)
        XCTAssertEqual(replaced.specialKeysLeftMapped([:], before: before, stillMapped: [.spotlight], mapped: []), [.spotlight: pauseResume],
                       "replaced by an ordinary shortcut")

        // A later change (or a keyboard plugged in or out) keeps the note
        // while the key is still mapped and drops it once it is not.
        let noted: [SpecialKey: MacroSlot] = [.mic: stopSpeech]
        XCTAssertEqual(cleared.specialKeysLeftMapped(noted, before: cleared, stillMapped: [.mic], mapped: []), noted)
        XCTAssertEqual(cleared.specialKeysLeftMapped(noted, before: cleared, stillMapped: [], mapped: []), [:])
        XCTAssertEqual(before.specialKeysLeftMapped([:], before: before, stillMapped: [], mapped: []), [:], "nothing changed")
    }

    /// #33, case 3: the Mic key was cleared from Stop speech while a keyboard
    /// kept its mapping (noted there). Assigning it to Read selected text
    /// then fails on a keyboard that ignores the write, so the change is
    /// refused and rolled back. The note survives both plans: the attempt's
    /// plan wants the Mic key, so it never names it in `stillMapped`.
    func testARefusedReassignmentKeepsTheNoteOfAKeyAKeyboardKeptMapped() {
        let stopSpeech = MacroSlot(.stopSpeech, 0)
        let readSelection = MacroSlot(.readSelection, 0)
        let cleared = MacroBindings.defaults
        let noted: [SpecialKey: MacroSlot] = [.mic: stopSpeech]

        // The attempt: the Mic key is wanted again and did not land.
        var attempt = cleared
        attempt.set(.special(.mic), for: readSelection)
        let during = attempt.specialKeysLeftMapped(noted, before: cleared, stillMapped: [], mapped: [])
        XCTAssertEqual(during, noted, "the refused assignment keeps the note")
        // The rollback plans the old bindings again; the keyboard still
        // keeps the entry, so the note stays on Stop speech.
        XCTAssertEqual(cleared.specialKeysLeftMapped(during, before: cleared, stillMapped: [.mic], mapped: []), noted)

        // The assignment landed: the key is in use again, no note.
        XCTAssertEqual(attempt.specialKeysLeftMapped(noted, before: cleared, stillMapped: [], mapped: [.mic]), [:])
        // A key that stays assigned and is unavailable (not this change's
        // doing) keeps a note only while `stillMapped` names it.
        XCTAssertEqual(attempt.specialKeysLeftMapped(noted, before: attempt, stillMapped: [], mapped: []), [:])
    }

    /// #33, case 4: the notes are saved, so after a relaunch a keyboard that
    /// still refuses the removal keeps the warning on the slot the key
    /// left; the first plan drops what the record no longer names.
    func testNotesOfKeysAKeyboardKeptMappedSurviveARelaunch() {
        let (defaults, cleanup) = freshDefaults()
        defer { cleanup() }
        XCTAssertEqual(MacroBindings.loadSpecialKeysLeftMapped(from: defaults), [:], "nothing saved")

        let notes: [SpecialKey: MacroSlot] = [.mic: MacroSlot(.stopSpeech, 0), .spotlight: MacroSlot(.pauseResume, 1)]
        MacroBindings.saveSpecialKeysLeftMapped(notes, to: defaults)
        let loaded = MacroBindings.loadSpecialKeysLeftMapped(from: defaults)
        XCTAssertEqual(loaded, notes)

        // The launch's first plan: the record still names the Mic key only.
        let bindings = MacroBindings.defaults
        XCTAssertEqual(bindings.specialKeysLeftMapped(loaded, before: bindings, stillMapped: [.mic], mapped: []),
                       [.mic: MacroSlot(.stopSpeech, 0)])

        // Cleared once nothing is left to report.
        MacroBindings.saveSpecialKeysLeftMapped([:], to: defaults)
        XCTAssertNil(defaults.object(forKey: MacroBindings.leftMappedDefaultsKey))

        // A note this build cannot read is left out; the rest is kept.
        let mixed = #"[{"key":"mic","action":"stopSpeech","index":0},{"key":"globe","action":"stopSpeech","index":1},"# +
            #"{"key":"dnd","action":"later","index":0},{"key":"spotlight","action":"pauseResume","index":7}]"#
        defaults.set(Data(mixed.utf8), forKey: MacroBindings.leftMappedDefaultsKey)
        XCTAssertEqual(MacroBindings.loadSpecialKeysLeftMapped(from: defaults), [.mic: MacroSlot(.stopSpeech, 0)])
        defaults.set(Data("not json".utf8), forKey: MacroBindings.leftMappedDefaultsKey)
        XCTAssertEqual(MacroBindings.loadSpecialKeysLeftMapped(from: defaults), [:])
    }
}
