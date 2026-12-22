import Carbon
import Foundation

/// Settings › Macros (owner, 2026-10-01): global shortcuts for Voice Hub's
/// actions, the same for either speech engine. Each action has up to two
/// shortcuts, recorded by pressing keys (so mouse-button utilities that send
/// key presses work too). Registered with Carbon `RegisterEventHotKey`, which
/// needs no Accessibility permission. F16 stays the default for dictation.
///
/// Everything here is pure (no registration, no UI) so it is unit-tested.
enum MacroAction: String, CaseIterable, Codable, Identifiable {
    case toggleDictation
    case readSelection
    case pauseResume
    case stopSpeech

    var id: String { rawValue }

    /// Localization key of the row title.
    var titleKey: String {
        switch self {
        case .toggleDictation: return "Start/stop dictation"
        case .readSelection: return "Read selected text aloud"
        case .pauseResume: return "Pause/resume speech"
        case .stopSpeech: return "Stop speech"
        }
    }

    /// Dictation shortcuts are off while Whisper is off (as the F16 key was).
    var needsWhisper: Bool { self == .toggleDictation }
}

/// One of an action's two shortcut slots.
struct MacroSlot: Hashable {
    let action: MacroAction
    let index: Int

    /// Carbon hot-key id: unique per slot, never 0.
    var hotKeyID: UInt32 {
        UInt32((MacroAction.allCases.firstIndex(of: action) ?? 0) * MacroBindings.slotCount + index + 1)
    }

    init(_ action: MacroAction, _ index: Int) {
        self.action = action
        self.index = index
    }

    init?(hotKeyID: UInt32) {
        let raw = Int(hotKeyID) - 1
        guard raw >= 0 else { return nil }
        let actionIndex = raw / MacroBindings.slotCount
        guard actionIndex < MacroAction.allCases.count else { return nil }
        self.init(MacroAction.allCases[actionIndex], raw % MacroBindings.slotCount)
    }

    /// Every slot, in display order.
    static var all: [MacroSlot] {
        MacroAction.allCases.flatMap { action in (0..<MacroBindings.slotCount).map { MacroSlot(action, $0) } }
    }
}

/// Why a recorded key combination is refused.
enum MacroShortcutProblem: Equatable {
    /// A plain typing key (letter, digit, space…) would stop the user typing it.
    case needsModifier
    /// A standard macOS shortcut such as ⌘C.
    case systemShortcut
}

/// What one key press does while a slot is recording.
enum MacroKeyPress: Equatable {
    /// Record this shortcut in the slot.
    case record(HotkeyConfig)
    /// Refuse it and keep listening.
    case keepListening(MacroShortcutProblem)
    /// Refuse a press of a special key's recording target and keep
    /// listening, with the reason (#33).
    case refused(SpecialKeyMessage)
}

struct MacroBindings: Equatable {
    static let slotCount = 2
    static let defaultsKey = "macros.bindings"

    private var table: [MacroAction: [HotkeyConfig?]]

    /// F16 starts/stops dictation; everything else starts unassigned.
    static let defaults = MacroBindings(table: [.toggleDictation: [.default, nil]])

    private init(table: [MacroAction: [HotkeyConfig?]]) {
        var full: [MacroAction: [HotkeyConfig?]] = [:]
        for action in MacroAction.allCases {
            let given = table[action] ?? []
            full[action] = (0..<Self.slotCount).map { $0 < given.count ? given[$0] : nil }
        }
        self.table = full
    }

    func shortcut(_ slot: MacroSlot) -> HotkeyConfig? {
        guard slot.index >= 0, slot.index < Self.slotCount else { return nil }
        return table[slot.action]?[slot.index] ?? nil
    }

    mutating func set(_ shortcut: HotkeyConfig?, for slot: MacroSlot) {
        guard slot.index >= 0, slot.index < Self.slotCount else { return }
        table[slot.action]?[slot.index] = shortcut
    }

    /// The action's first assigned shortcut (shown on the dictation card).
    func primary(_ action: MacroAction) -> HotkeyConfig? {
        (0..<Self.slotCount).lazy.compactMap { shortcut(MacroSlot(action, $0)) }.first
    }

    /// Other slots holding the same shortcut as `slot`.
    func conflicts(for slot: MacroSlot) -> [MacroSlot] {
        guard let mine = shortcut(slot) else { return [] }
        return MacroSlot.all.filter { $0 != slot && shortcut($0) == mine }
    }

    /// The slots to register now, with their shortcuts. A shortcut used twice
    /// is registered once, for its first slot in display order; dictation is
    /// skipped while Whisper is off. A special key is registered as the F-key
    /// `specialKeyCodes` says it is mapped to, and skipped while it has none.
    func registrable(whisperOn: Bool,
                     specialKeyCodes: [SpecialKey: UInt32] = [:]) -> [(slot: MacroSlot, shortcut: HotkeyConfig)] {
        var seen = Set<HotkeyConfig>()
        var out: [(slot: MacroSlot, shortcut: HotkeyConfig)] = []
        for slot in MacroSlot.all {
            guard var shortcut = shortcut(slot), !seen.contains(shortcut) else { continue }
            seen.insert(shortcut)
            if slot.action.needsWhisper && !whisperOn { continue }
            if let special = shortcut.special {
                guard let code = specialKeyCodes[special] else { continue }
                shortcut = .special(special, keyCode: code)
            }
            out.append((slot, shortcut))
        }
        return out
    }

    // MARK: - Special keys (#6)

    /// The special keys assigned, in display order, each once.
    var specialKeys: [SpecialKey] {
        var keys: [SpecialKey] = []
        for slot in MacroSlot.all {
            if let key = shortcut(slot)?.special, !keys.contains(key) { keys.append(key) }
        }
        return keys
    }

    /// Key codes of the ordinary shortcuts (any modifiers). An F13–F20 key
    /// among them is not free for a special key.
    var ordinaryKeyCodes: Set<UInt32> {
        Set(MacroSlot.all.compactMap { slot in
            shortcut(slot).flatMap { $0.special == nil ? $0.keyCode : nil }
        })
    }

    /// Another slot that already holds `key`.
    func slot(holding key: SpecialKey, except slot: MacroSlot) -> MacroSlot? {
        MacroSlot.all.first { $0 != slot && shortcut($0)?.special == key }
    }

    /// The first slot holding an ordinary shortcut on `keyCode` (any
    /// modifiers).
    func slot(usingKeyCode keyCode: UInt32) -> MacroSlot? {
        MacroSlot.all.first { slot in
            guard let shortcut = shortcut(slot) else { return false }
            return shortcut.special == nil && shortcut.keyCode == keyCode
        }
    }

    /// Why `shortcut` cannot go into `slot`: a special key another slot
    /// already holds (refused with the usual conflict wording), or one the
    /// mapping cannot take. `plan` previews the mapping for the bindings it is
    /// given; nil when special keys are not being mapped (tests, RenderCheck).
    /// Ordinary shortcuts keep their own rules (`problem(with:)`): nil.
    func specialKeyRefusal(_ shortcut: HotkeyConfig?, for slot: MacroSlot,
                           plan: (MacroBindings) -> SpecialKeyMappingPlan?) -> SpecialKeyMessage? {
        guard let key = shortcut?.special else { return nil }
        if let other = self.slot(holding: key, except: slot) {
            return .alsoUsed(key.titleKey, by: other.action.titleKey)
        }
        var candidate = self
        candidate.set(shortcut, for: slot)
        guard let problem = plan(candidate)?.problems[key] else { return nil }
        return .problem(problem, shown: key.titleKey, usedBy: candidate.user(of: problem))
    }

    /// The action whose ordinary shortcut uses the F-key that a hand-made
    /// mapping sends a special key to.
    func user(of problem: SpecialKeyProblem) -> String? {
        guard case .sendsKeyInUse(let target) = problem else { return nil }
        return slot(usingKeyCode: target.carbonKeyCode)?.action.titleKey
    }

    /// Keys a keyboard kept Voice Hub's mapping of (`stillMapped`) that no
    /// slot reports (`leftMapped`): a key sent to its recording target only
    /// while a slot recorded, never assigned, whose removal a keyboard
    /// refused or ignored. Settings reports these under Macros.
    static func specialKeysKeptMapped(_ stillMapped: [SpecialKey],
                                      leftMapped: [SpecialKey: MacroSlot]) -> [SpecialKey] {
        stillMapped.filter { leftMapped[$0] == nil }
    }

    /// The special keys taken out of a slot whose Voice Hub mapping is still
    /// on some keyboard (#19), with the slot each one left: `noted` (from
    /// earlier changes) plus every key that left a slot between `before` and
    /// these bindings, kept only while `stillMapped` names the key. Settings
    /// and the CLI report each one on that slot.
    ///
    /// A noted key this change assigns to a slot again, whose mapping did not
    /// land (not in `mapped`), keeps its note (#33): the assignment is about
    /// to be refused and rolled back, and the plan made for it never names
    /// the key in `stillMapped` (it is wanted there), though nothing took the
    /// kept entry out. The rollback's plan then decides, as for any change.
    func specialKeysLeftMapped(_ noted: [SpecialKey: MacroSlot], before: MacroBindings,
                               stillMapped: [SpecialKey], mapped: Set<SpecialKey>) -> [SpecialKey: MacroSlot] {
        func assignedAgain(_ key: SpecialKey) -> Bool {
            !mapped.contains(key) && specialKeys.contains(key) && !before.specialKeys.contains(key)
        }
        var out = noted.filter { stillMapped.contains($0.key) || assignedAgain($0.key) }
        for slot in MacroSlot.all {
            guard let key = before.shortcut(slot)?.special, shortcut(slot)?.special != key,
                  stillMapped.contains(key) else { continue }
            out[key] = slot
        }
        return out
    }

    /// The same bindings with each special key's F-key updated to where it
    /// is mapped now (saved, so an older build reading them still sees that
    /// function key).
    func withSpecialKeyCodes(_ codes: [SpecialKey: UInt32]) -> MacroBindings {
        var copy = self
        for slot in MacroSlot.all {
            guard let key = shortcut(slot)?.special, let code = codes[key] else { continue }
            copy.table[slot.action]?[slot.index] = .special(key, keyCode: code)
        }
        return copy
    }

    /// Where `specialKeysLeftMapped` is kept between launches (#33): a
    /// keyboard that still refuses the removal after a relaunch keeps the
    /// warning on the slot the key left. The first plan after launch drops
    /// every note the record no longer names (another boot voids it).
    static let leftMappedDefaultsKey = "macros.specialKeysLeftMapped"

    private struct StoredNote: Codable {
        var key: String
        var action: String
        var index: Int
    }

    /// The saved notes. An unreadable list, or a note naming a key, action
    /// or slot this build does not know, is left out.
    static func loadSpecialKeysLeftMapped(from defaults: UserDefaults) -> [SpecialKey: MacroSlot] {
        guard let data = defaults.data(forKey: leftMappedDefaultsKey),
              let stored = try? JSONDecoder().decode([StoredNote].self, from: data) else { return [:] }
        var out: [SpecialKey: MacroSlot] = [:]
        for note in stored {
            guard let key = SpecialKey(rawValue: note.key), let action = MacroAction(rawValue: note.action),
                  (0..<slotCount).contains(note.index) else { continue }
            out[key] = MacroSlot(action, note.index)
        }
        return out
    }

    static func saveSpecialKeysLeftMapped(_ notes: [SpecialKey: MacroSlot], to defaults: UserDefaults) {
        guard !notes.isEmpty else {
            defaults.removeObject(forKey: leftMappedDefaultsKey)
            return
        }
        let stored = notes.sorted { $0.key.rawValue < $1.key.rawValue }
            .map { StoredNote(key: $0.key.rawValue, action: $0.value.action.rawValue, index: $0.value.index) }
        if let data = try? JSONEncoder().encode(stored) { defaults.set(data, forKey: leftMappedDefaultsKey) }
    }

    /// Plain typing keys and standard macOS shortcuts would hijack normal use
    /// in every app, so they are refused when recorded.
    static func problem(with shortcut: HotkeyConfig) -> MacroShortcutProblem? {
        if shortcut.special != nil { return nil }   // one key, never typed
        let mods = shortcut.modifiers & UInt32(cmdKey | optionKey | controlKey | shiftKey)
        if mods == 0 || mods == UInt32(shiftKey) {
            return functionKeys.contains(Int(shortcut.keyCode)) ? nil : .needsModifier
        }
        if mods == UInt32(cmdKey), commandReserved.contains(Int(shortcut.keyCode)) { return .systemShortcut }
        if mods == UInt32(cmdKey | shiftKey), shortcut.keyCode == UInt32(kVK_ANSI_Z) { return .systemShortcut }
        return nil
    }

    /// What a key press while recording a slot does: record the key and
    /// modifiers pressed, or keep listening with the reason it is refused.
    ///
    /// A special key (#6) sends no key code, so while a slot records, Voice
    /// Hub sends each special key it can to its recording target
    /// (`listening`, from `SpecialKeyMappingPlan.recordableKeyCodes`). What a
    /// press of a target means is `SpecialKeyMapper.recordingPress` (#33):
    /// on its own it is the special key, and with ⌘, ⌥, ⌃ or ⇧ it is refused,
    /// never saved as the target, which nothing sends once recording ends.
    /// A press from a Japanese (JIS) keyboard (`fromJISKeyboard`), which has
    /// keys of its own on the targets, is never taken for a special key: on
    /// its own it is refused (pointing at the Special key menu), and with
    /// ⌘, ⌥ or ⌃ it stays the ordinary shortcut it always was. The special
    /// key is recorded without the target's key code (its F-key comes from
    /// the mapping, never from here).
    ///
    /// Every other press records exactly the key pressed. An F1–F20 press is
    /// always that F-key, whatever `listening` says: a real F-key, a mouse
    /// button sending one, or an F-key someone else's mapping sends a special
    /// key to (the `hidutil` workaround) all look the same.
    static func keyPress(keyCode: UInt32, modifiers: UInt32, listening: [UInt32: SpecialKey] = [:],
                         fromJISKeyboard: Bool = false) -> MacroKeyPress {
        let held = modifiers & UInt32(cmdKey | optionKey | controlKey | shiftKey)
        switch SpecialKeyMapper.recordingPress(keyCode: keyCode, modified: held != 0, listening: listening,
                                               fromJISKeyboard: fromJISKeyboard) {
        case .special(let key):
            return .record(.special(key))
        case .specialWithModifiers(let key):
            return .refused(.withModifiers(shown: key.titleKey))
        case .ambiguousOnJIS:
            return .refused(.chooseOnJISKeyboard)
        case .ordinary:
            break
        }
        let shortcut = HotkeyConfig(keyCode: keyCode, modifiers: modifiers)
        if let problem = problem(with: shortcut) { return .keepListening(problem) }
        return .record(shortcut)
    }

    private static let functionKeys: Set<Int> = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ]

    /// ⌘ + these is Copy, Paste, Cut, Undo, Select All, Quit, Close, Save, New,
    /// Open, Print, Find, app switching and Spotlight.
    private static let commandReserved: Set<Int> = [
        kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_Z, kVK_ANSI_A, kVK_ANSI_Q, kVK_ANSI_W,
        kVK_ANSI_S, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_F, kVK_Tab, kVK_Space,
    ]

    // MARK: - Persistence

    /// One saved shortcut. `special` (#6) is left out for ordinary keys, so
    /// their saved form is unchanged; older builds ignore it and read the
    /// F-key behind the special key.
    private struct Stored: Codable {
        var keyCode: UInt32
        var modifiers: UInt32
        var special: String?

        init(_ shortcut: HotkeyConfig) {
            keyCode = shortcut.keyCode
            modifiers = shortcut.modifiers
            special = shortcut.special?.rawValue
        }

        /// A special key a later build added and this one does not know
        /// stays the function key it was saved with.
        var shortcut: HotkeyConfig {
            if let special, let key = SpecialKey(rawValue: special) { return .special(key, keyCode: keyCode) }
            return HotkeyConfig(keyCode: keyCode, modifiers: modifiers)
        }
    }

    /// Saved bindings, or — on first launch with Macros — the defaults with the
    /// dictation key the user had chosen before (`legacyDictation`).
    static func load(from defaults: UserDefaults, legacyDictation: HotkeyConfig?) -> MacroBindings {
        if let data = defaults.data(forKey: defaultsKey),
           let stored = try? JSONDecoder().decode([String: [Stored?]].self, from: data) {
            var table: [MacroAction: [HotkeyConfig?]] = [:]
            for (key, slots) in stored {
                guard let action = MacroAction(rawValue: key) else { continue }
                table[action] = slots.map { $0?.shortcut }
            }
            return MacroBindings(table: table)
        }
        var bindings = Self.defaults
        if let legacyDictation { bindings.set(legacyDictation, for: MacroSlot(.toggleDictation, 0)) }
        return bindings
    }

    func save(to defaults: UserDefaults) {
        var stored: [String: [Stored?]] = [:]
        for action in MacroAction.allCases {
            stored[action.rawValue] = (0..<Self.slotCount).map { index in
                shortcut(MacroSlot(action, index)).map(Stored.init)
            }
        }
        if let data = try? JSONEncoder().encode(stored) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}

/// How one assigned slot fared at registration.
enum MacroRegistration: Equatable {
    case active
    /// Not live right now (dictation while Whisper is off, or while recording).
    case off
    /// The same shortcut is assigned to an earlier slot, which gets it.
    case duplicate
    /// macOS refused it, usually because another app already uses it.
    case failed(OSStatus)
    /// A special key (#6) that could not be mapped to an F13–F20 key.
    case specialKeyUnavailable(SpecialKeyProblem)

    /// Refused because another app (or macOS) already registered it.
    var takenElsewhere: Bool {
        if case .failed(let status) = self { return status == OSStatus(eventHotKeyExistsErr) }
        return false
    }
}
