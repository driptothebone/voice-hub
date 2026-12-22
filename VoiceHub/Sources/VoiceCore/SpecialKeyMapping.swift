import Foundation

// Special top-row keys as one-press macro shortcuts (issue #6).
//
// The microphone, Do Not Disturb and Spotlight keys on recent Mac keyboards
// send a HID usage that macOS handles itself, never a key code, so Carbon
// `RegisterEventHotKey` cannot see them. Voice Hub maps such a key to a free
// F13–F20 key through the user key mapping (the `UserKeyMapping` property that
// `hidutil property --matching … --set` changes) of each keyboard, and
// registers that F-key as usual. Each keyboard's own list is changed on its
// own, never the whole Mac's at once: a whole-Mac write replaces every
// keyboard's list, and with it any remap made for one keyboard alone.
//
// Everything in this file is pure Foundation (no IOKit), so the Linux tests run
// it: choosing a free F-key, reusing a mapping someone made by hand, merging
// into each keyboard's mapping, and adding or removing only Voice Hub's own
// entries. The Mac reads and writes the property in `HIDUserKeyMapping.swift`.

/// A special top-row key that can be assigned to a macro.
enum SpecialKey: String, CaseIterable, Codable {
    /// Microphone (Dictation) key: Consumer page 0x0C, usage 0xCF "Voice Command".
    case mic
    /// Do Not Disturb key: Generic Desktop page 0x01, usage 0x9B "System Do Not Disturb".
    case doNotDisturb = "dnd"
    /// Spotlight key: Consumer page 0x0C, usage 0x221 "AC Search".
    case spotlight

    var usagePage: UInt64 {
        switch self {
        case .mic, .spotlight: return 0x0C
        case .doNotDisturb: return 0x01
        }
    }

    var usage: UInt64 {
        switch self {
        case .mic: return 0xCF
        case .doNotDisturb: return 0x9B
        case .spotlight: return 0x221
        }
    }

    /// The key as the user key mapping writes it: page in the upper 32 bits,
    /// usage in the lower (as `hidutil` takes it, e.g. 0xC000000CF).
    var hidUsage: UInt64 { usagePage << 32 | usage }

    /// Localization key of the name a slot shows ("Mic key"), never the F-key.
    var titleKey: String {
        switch self {
        case .mic: return "Mic key"
        case .doNotDisturb: return "Do Not Disturb key"
        case .spotlight: return "Spotlight key"
        }
    }

    /// Localization key of the sentence saying what macOS no longer does with
    /// the key while it is assigned.
    var lostFunctionKey: String {
        switch self {
        case .mic: return "While the Mic key is assigned here, it does not start macOS Dictation."
        case .doNotDisturb: return "While the Do Not Disturb key is assigned here, it does not turn Do Not Disturb on or off."
        case .spotlight: return "While the Spotlight key is assigned here, it does not open Spotlight."
        }
    }

    /// The key a typed name means: `mic`, `dnd`, `spotlight`, the longer
    /// spellings, or the name Settings shows ("Mic key"). Case, spaces, `-`
    /// and `_` are ignored.
    static func named(_ text: String) -> SpecialKey? {
        let squashed = text.lowercased().filter { !" _-".contains($0) }
        for key in allCases {
            let title = key.titleKey.lowercased().filter { $0 != " " }
            let names = [key.rawValue, key.rawValue + "key", title] + key.extraNames
            if names.contains(squashed) { return key }
        }
        return nil
    }

    private var extraNames: [String] {
        switch self {
        case .mic: return ["microphone", "microphonekey"]
        case .doNotDisturb: return ["donotdisturb"]
        case .spotlight: return []
        }
    }

    /// Where the key is sent while a slot records, so a press reaches the
    /// recorder as a key code of its own (see `RecordingTargetKey`).
    var recordingTarget: RecordingTargetKey {
        switch self {
        case .mic: return .keypadComma
        case .doNotDisturb: return .international1
        case .spotlight: return .international3
        }
    }
}

/// The keys special keys are sent to only while a slot records (#6), one
/// fixed key per special key. Never an F13–F20 key: an F-key may be a real
/// key or a mouse button, and pressing one always records that F-key.
///
/// Each is a keyboard-page usage that macOS turns into its own virtual key
/// code (IOHIDFamily's USB → ADB table, `Cosmo_USB2ADB.c`: 0x85 → 0x5F,
/// 0x87 → 0x5E, 0x89 → 0x5D, matching `kVK_JIS_KeypadComma`,
/// `kVK_JIS_Underscore` and `kVK_JIS_Yen`). They exist only on Japanese
/// (JIS) keyboards, and the recorder refuses them without ⌘, ⌥ or ⌃
/// (`MacroBindings.problem(with:)`). A press of one from a JIS keyboard is
/// never taken for a special key, so nothing that could be recorded before
/// changes meaning (`SpecialKeyMapper.recordingPress`, #33). Keypad = and
/// keypad Clear are left out: every Apple numeric keypad has them.
enum RecordingTargetKey: CaseIterable {
    /// Keypad comma (Keyboard page 0x07, usage 0x85).
    case keypadComma
    /// International1, the JIS Ro / underscore key (0x07 / 0x87).
    case international1
    /// International3, the JIS Yen key (0x07 / 0x89).
    case international3

    /// Keyboard page usage in `hidutil` form.
    var hidUsage: UInt64 {
        switch self {
        case .keypadComma: return 0x7_0000_0085
        case .international1: return 0x7_0000_0087
        case .international3: return 0x7_0000_0089
        }
    }

    /// Carbon virtual key code. Written out here so this file builds without
    /// Carbon; MacrosTests checks them against `Events.h` on the Mac.
    var carbonKeyCode: UInt32 {
        switch self {
        case .keypadComma: return 0x5F
        case .international1: return 0x5E
        case .international3: return 0x5D
        }
    }
}

/// What a press of a key code means while a slot records (#6, #33).
enum RecordingPress: Equatable {
    /// Not a recording target Voice Hub sent a special key to: the key
    /// pressed, recorded or refused by the usual rules.
    case ordinary
    /// The special key Voice Hub sent to this target, pressed on its own.
    case special(SpecialKey)
    /// That special key pressed with ⌘, ⌥, ⌃ or ⇧. Refused: a special key
    /// is one key on its own, and the chord would hold the recording
    /// target, which nothing sends once recording ends.
    case specialWithModifiers(SpecialKey)
    /// A recording target pressed on its own on a Japanese (JIS) keyboard,
    /// which has a key of its own on that code (¥, ろ, keypad comma), so
    /// the press cannot be told from the special key. Refused, as such a
    /// plain key always was, pointing at the Special key menu.
    case ambiguousOnJIS
}

extension SpecialKeyMapper {
    /// What a press means while a slot records. `listening`: the recording
    /// targets Voice Hub sent a special key to for this recording
    /// (`SpecialKeyMappingPlan.recordableKeyCodes`). `modified`: ⌘, ⌥, ⌃ or
    /// ⇧ is held. `fromJISKeyboard`: the press came from a Japanese (JIS)
    /// keyboard, the only kind with keys of its own on the targets.
    ///
    /// On any other keyboard a target can only come from the special key,
    /// so it is that key, and with a modifier it is refused, never recorded
    /// as the target (#33). On a JIS keyboard it may be the physical key: on
    /// its own it is refused (as a plain key always was), and with ⌘, ⌥ or
    /// ⌃ it stays the ordinary shortcut it was before special keys existed.
    static func recordingPress(keyCode: UInt32, modified: Bool, listening: [UInt32: SpecialKey],
                               fromJISKeyboard: Bool) -> RecordingPress {
        guard let key = listening[keyCode], key.recordingTarget.carbonKeyCode == keyCode else { return .ordinary }
        if fromJISKeyboard { return modified ? .ordinary : .ambiguousOnJIS }
        return modified ? .specialWithModifiers(key) : .special(key)
    }
}

/// The F13–F20 keys a special key may be mapped to.
enum MappingFunctionKey: Int, CaseIterable {
    case f13 = 13, f14, f15, f16, f17, f18, f19, f20

    /// Keyboard page 0x07 usage (F13 = 0x68 … F20 = 0x6F) in `hidutil` form.
    var hidUsage: UInt64 { 0x7_0000_0000 | UInt64(0x68 + rawValue - 13) }

    /// Carbon virtual key code (`kVK_F13` … `kVK_F20`). Written out here so
    /// this file builds without Carbon; MacrosTests checks them on the Mac.
    var carbonKeyCode: UInt32 {
        switch self {
        case .f13: return 105
        case .f14: return 107
        case .f15: return 113
        case .f16: return 106
        case .f17: return 64
        case .f18: return 79
        case .f19: return 80
        case .f20: return 90
        }
    }

    var name: String { "F\(rawValue)" }

    init?(hidUsage: UInt64) {
        guard let key = Self.allCases.first(where: { $0.hidUsage == hidUsage }) else { return nil }
        self = key
    }

    init?(carbonKeyCode: UInt32) {
        guard let key = Self.allCases.first(where: { $0.carbonKeyCode == carbonKeyCode }) else { return nil }
        self = key
    }

    /// The order free keys are tried in: F20 first, F16 (Voice Hub's default
    /// dictation key) last.
    static let searchOrder: [MappingFunctionKey] = [.f20, .f19, .f18, .f17, .f15, .f14, .f13, .f16]
}

/// One user key mapping entry (`HIDKeyboardModifierMappingSrc` → `…Dst`).
///
/// `voiceHub`: the entry carries Voice Hub's tag. Every entry Voice Hub
/// writes has it (one extra key next to Src and Dst, which macOS ignores:
/// the keyboard filter looks up only those two). An entry without it is
/// someone else's, even when its source and destination are the same as
/// one Voice Hub would write, so the two never compare equal: Clear or Quit
/// can never remove a workaround that wrote the very same remap.
struct KeyMappingEntry: Hashable, Codable {
    var src: UInt64
    var dst: UInt64
    var voiceHub: Bool

    init(src: UInt64, dst: UInt64, voiceHub: Bool = false) {
        self.src = src
        self.dst = dst
        self.voiceHub = voiceHub
    }

    /// Voice Hub's own entry sending `src` to `dst`.
    static func ours(_ src: UInt64, _ dst: UInt64) -> KeyMappingEntry {
        KeyMappingEntry(src: src, dst: dst, voiceHub: true)
    }

    private enum CodingKeys: String, CodingKey { case src, dst, voiceHub }

    /// A record entry saved before the tag existed reads as untagged, so it
    /// never makes an entry Voice Hub's.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        src = try container.decode(UInt64.self, forKey: .src)
        dst = try container.decode(UInt64.self, forKey: .dst)
        voiceHub = try container.decodeIfPresent(Bool.self, forKey: .voiceHub) ?? false
    }
}

/// Why a special key could not be mapped.
enum SpecialKeyProblem: Equatable {
    /// Every F13–F20 key is used by another macro or by an existing mapping.
    case noFreeKey
    /// An existing mapping, not Voice Hub's, already sends the key elsewhere
    /// (not to an F13–F20 key). Voice Hub never changes it.
    case remappedElsewhere
    /// An existing mapping, not Voice Hub's, already sends the key to this
    /// F-key, and another macro uses that F-key.
    case sendsKeyInUse(MappingFunctionKey)
    /// An existing mapping, not Voice Hub's, already sends the key to this
    /// F-key, and a different mapping (another key, on any keyboard) sends
    /// that F-key too, so that other key would fire the same macro (#19).
    case sendsSharedKey(MappingFunctionKey)
    /// The key mapping could not be read or written.
    case unavailable
}

/// A keyboard-like HID service, by its registry ID. Each one has its own user
/// key mapping (`hidutil property --matching … --set`), which may hold
/// entries someone made for that keyboard alone.
typealias KeyMappingServiceID = UInt64

/// Voice Hub's entries to take out of and put into one service's mapping.
struct KeyMappingChange: Equatable {
    var remove: [KeyMappingEntry] = []
    var add: [KeyMappingEntry] = []
}

/// What to do to each service's user key mapping, and the outcome per key.
struct SpecialKeyMappingPlan: Equatable {
    /// Keys ready to register, with the F-key each one sends.
    var keys: [SpecialKey: MappingFunctionKey] = [:]
    /// Keys that cannot be used now.
    var problems: [SpecialKey: SpecialKeyProblem] = [:]
    /// Per service, Voice Hub's own entries to take out and put in. Only
    /// services that change are listed.
    var changes: [KeyMappingServiceID: KeyMappingChange] = [:]
    /// The record to save BEFORE writing: per service, everything Voice Hub
    /// owns before or after, so a crash between the writes never leaves an
    /// entry of ours that the record does not name.
    var ownedWhileWriting: [KeyMappingServiceID: [KeyMappingEntry]] = [:]
    /// The record to save once every service is written.
    var owned: [KeyMappingServiceID: [KeyMappingEntry]] = [:]
    /// Keys no longer wanted whose Voice Hub entry is still on at least one
    /// keyboard after `apply`, because that keyboard refused or ignored the
    /// removal (#19). Their macOS function did not come back everywhere; the
    /// record keeps naming the entry, so the next plan tries again.
    var stillMapped: [SpecialKey] = []

    /// Keys sent to their F-key by someone else's mapping (the `hidutil`
    /// workaround), which Voice Hub reuses.
    var reused: Set<SpecialKey> = []
    /// While a slot records: the keys Voice Hub sends to their recording
    /// target (`SpecialKey.recordingTarget`) with its own entry, on every
    /// keyboard, so pressing one records it. Empty otherwise.
    var recordable: Set<SpecialKey> = []

    var needsWrite: Bool { !changes.isEmpty }

    /// The key codes an unmodified press of which, while a slot records,
    /// means the special key itself: the recording targets of `recordable`.
    /// Never an F-key: an F13–F20 press always records that F-key.
    var recordableKeyCodes: [UInt32: SpecialKey] {
        var out: [UInt32: SpecialKey] = [:]
        for key in recordable { out[key.recordingTarget.carbonKeyCode] = key }
        return out
    }
}

enum SpecialKeyMapper {
    /// Plan the mapping for `wanted` (in Settings order).
    ///
    /// - `current`: each service's user key mapping now (every entry,
    ///   whoever made it).
    /// - `owned`: Voice Hub's record of the entries it added, per service.
    ///   Only an entry that carries Voice Hub's tag and is in both the record
    ///   and that service's mapping, exactly, is Voice Hub's; everything else
    ///   is someone else's and is never changed.
    /// - `busyKeyCodes`: Carbon key codes other macros use (any modifiers). An
    ///   F-key among them is not free.
    /// - `reserved`: the F-key each key had in Voice Hub's last plan (see
    ///   `SpecialKeyMappingController`), kept while it is still free.
    /// - `recording`: a slot is recording (#6).
    ///
    /// For each key, one F-key for every keyboard (one hot key is registered):
    /// an existing foreign mapping to an F13–F20 key, on any keyboard, is
    /// reused (the `hidutil` workaround), and keyboards without it get Voice
    /// Hub's entry to the same F-key; Voice Hub's own entry is kept while its
    /// F-key stays free, then its reserved F-key; otherwise the first free
    /// F-key in `searchOrder` is taken. Free means: no other macro uses it,
    /// and no foreign entry on any keyboard sends to it or remaps it. A
    /// foreign mapping is reused only when no other foreign entry, on any
    /// keyboard, sends its F-key too (#19): that other key would fire the
    /// same macro.
    ///
    /// While recording, every special key, assigned or not, is sent to its
    /// recording target instead (`recordable`), so a press reaches the
    /// recorder as a key code no real F-key or mouse button sends. An
    /// assigned key still gets its F-key in `keys` (saved in its shortcut,
    /// and taken by no other key), and goes back to it once recording ends.
    /// A key is left out (and keeps what it had) when someone else's mapping,
    /// on any keyboard, handles it (the workaround) or touches its target.
    static func plan(wanted: [SpecialKey], current: [KeyMappingServiceID: [KeyMappingEntry]],
                     owned: [KeyMappingServiceID: [KeyMappingEntry]], busyKeyCodes: Set<UInt32>,
                     reserved: [SpecialKey: MappingFunctionKey] = [:], recording: Bool = false) -> SpecialKeyMappingPlan {
        var wantedKeys: [SpecialKey] = []
        for key in wanted where !wantedKeys.contains(key) { wantedKeys.append(key) }

        let services = current.keys.sorted()
        var ours: [KeyMappingServiceID: [KeyMappingEntry]] = [:]
        var foreign: [KeyMappingServiceID: [KeyMappingEntry]] = [:]
        for service in services {
            let entries = current[service] ?? []
            let recorded = Set(owned[service] ?? [])
            func isOurs(_ entry: KeyMappingEntry) -> Bool { entry.voiceHub && recorded.contains(entry) }
            ours[service] = unique(entries.filter(isOurs))
            foreign[service] = entries.filter { !isOurs($0) }
        }
        let allForeign = services.flatMap { foreign[$0] ?? [] }
        let allOurs = services.flatMap { ours[$0] ?? [] }
        let foreignTouched = Set(allForeign.flatMap { [$0.src, $0.dst] })
        let busy = Set(MappingFunctionKey.allCases.filter { busyKeyCodes.contains($0.carbonKeyCode) })

        var plan = SpecialKeyMappingPlan()
        var taken = Set<MappingFunctionKey>()
        var needsKey: [SpecialKey] = []

        func isFree(_ key: MappingFunctionKey) -> Bool {
            !busy.contains(key) && !taken.contains(key) && !foreignTouched.contains(key.hidUsage)
        }

        // Pass 1: foreign mappings of a wanted key win; they are reused or
        // block the key, and are never changed.
        for key in wantedKeys {
            var targets: [UInt64] = []
            for entry in allForeign where entry.src == key.hidUsage && !targets.contains(entry.dst) {
                targets.append(entry.dst)
            }
            guard let first = targets.first else {
                needsKey.append(key)
                continue
            }
            // Sent elsewhere, or to different keys on different keyboards.
            guard targets.count == 1, let target = MappingFunctionKey(hidUsage: first) else {
                plan.problems[key] = .remappedElsewhere
                continue
            }
            if busy.contains(target) || taken.contains(target) {
                plan.problems[key] = .sendsKeyInUse(target)
            } else if allForeign.contains(where: { $0.src != key.hidUsage && $0.dst == target.hidUsage }) {
                // Another key (say F19 on a second keyboard) also sends this
                // F-key: reusing it would let that key fire this macro.
                plan.problems[key] = .sendsSharedKey(target)
            } else {
                plan.keys[key] = target
                plan.reused.insert(key)
                taken.insert(target)
            }
        }
        // Pass 2: keep Voice Hub's own F-key while it is still free.
        var rest: [SpecialKey] = []
        for key in needsKey {
            if let target = allOurs.filter({ $0.src == key.hidUsage })
                .compactMap({ MappingFunctionKey(hidUsage: $0.dst) }).first(where: isFree) {
                plan.keys[key] = target
                taken.insert(target)
            } else {
                rest.append(key)
            }
        }
        // Pass 2b: then the F-key it had in the last plan (while recording,
        // its entry sends the recording target, not the F-key).
        var last: [SpecialKey] = []
        for key in rest {
            if let target = reserved[key], isFree(target) {
                plan.keys[key] = target
                taken.insert(target)
            } else {
                last.append(key)
            }
        }
        // Pass 3: a free F-key for each remaining key.
        for key in last {
            guard let target = MappingFunctionKey.searchOrder.first(where: isFree) else {
                plan.problems[key] = .noFreeKey
                continue
            }
            plan.keys[key] = target
            taken.insert(target)
        }

        // While recording: every key no foreign mapping handles, and whose
        // recording target no foreign mapping touches, is sent to that target.
        if recording {
            let foreignSources = Set(allForeign.map(\.src))
            plan.recordable = Set(SpecialKey.allCases.filter {
                !foreignSources.contains($0.hidUsage) && !foreignTouched.contains($0.recordingTarget.hidUsage)
            })
        }
        let entryKeys = wantedKeys + SpecialKey.allCases.filter { plan.recordable.contains($0) && !wantedKeys.contains($0) }

        // Per service: Voice Hub's entry for each mapped key, except where
        // that keyboard's own mapping already handles the key.
        for service in services {
            let mine = ours[service] ?? []
            let theirs = foreign[service] ?? []
            let desired = entryKeys.compactMap { key -> KeyMappingEntry? in
                if plan.recordable.contains(key) { return .ours(key.hidUsage, key.recordingTarget.hidUsage) }
                guard let target = plan.keys[key], !theirs.contains(where: { $0.src == key.hidUsage }) else { return nil }
                return .ours(key.hidUsage, target.hidUsage)
            }
            let change = KeyMappingChange(remove: mine.filter { !desired.contains($0) },
                                          add: desired.filter { !mine.contains($0) })
            if !change.remove.isEmpty || !change.add.isEmpty { plan.changes[service] = change }
            if !desired.isEmpty { plan.owned[service] = desired }
            let whileWriting = unique(mine + desired)
            if !whileWriting.isEmpty { plan.ownedWhileWriting[service] = whileWriting }
        }
        return plan
    }

    /// Apply `remove`/`add` to the raw mapping items, keeping every other
    /// item as it is and where it is (including items this code cannot read).
    /// An item is removed only when it reads as exactly one of `remove`, tag
    /// included (an untagged item is never Voice Hub's); an entry in `add` is
    /// appended unless the mapping already holds it.
    static func merge<Item>(_ items: [Item], remove: [KeyMappingEntry], add: [KeyMappingEntry],
                            entry: (Item) -> KeyMappingEntry?, make: (KeyMappingEntry) -> Item) -> [Item] {
        let removing = Set(remove)
        var out = items.filter { item in entry(item).map { !removing.contains($0) } ?? true }
        let present = Set(out.compactMap(entry))
        for new in unique(add) where !present.contains(new) { out.append(make(new)) }
        return out
    }

    private static func unique(_ entries: [KeyMappingEntry]) -> [KeyMappingEntry] {
        var seen = Set<KeyMappingEntry>()
        return entries.filter { seen.insert($0).inserted }
    }
}

/// Voice Hub's record of the entries it added, per service, so it adds and
/// removes only those. An entry is Voice Hub's only when it also carries the
/// tag (`KeyMappingEntry.voiceHub`); the record still guards a registry ID
/// reused by another keyboard, and a crash between writes. The record
/// belongs to one boot session: macOS clears every user key mapping at
/// restart, and registry IDs are only unique within a session, so a record
/// from another session is void.
enum SpecialKeyMappingRecord {
    static let defaultsKey = "macros.specialKeyMappings"

    private struct Stored: Codable {
        var session: String
        var services: [String: [KeyMappingEntry]]
    }

    /// An unreadable record, or one from another session, counts as empty:
    /// then nothing in the mapping is treated as Voice Hub's, so nothing is
    /// removed.
    static func load(from defaults: UserDefaults, session: String) -> [KeyMappingServiceID: [KeyMappingEntry]] {
        guard let data = defaults.data(forKey: defaultsKey),
              let stored = try? JSONDecoder().decode(Stored.self, from: data),
              stored.session == session else { return [:] }
        var out: [KeyMappingServiceID: [KeyMappingEntry]] = [:]
        for (id, entries) in stored.services {
            guard let service = KeyMappingServiceID(id), !entries.isEmpty else { continue }
            out[service] = entries
        }
        return out
    }

    static func save(_ owned: [KeyMappingServiceID: [KeyMappingEntry]], session: String, to defaults: UserDefaults) {
        let services = owned.filter { !$0.value.isEmpty }
        if services.isEmpty {
            defaults.removeObject(forKey: defaultsKey)
            return
        }
        let stored = Stored(session: session,
                            services: Dictionary(uniqueKeysWithValues: services.map { (String($0.key), $0.value) }))
        if let data = try? JSONEncoder().encode(stored) { defaults.set(data, forKey: defaultsKey) }
    }
}

/// Reads and writes the user key mapping of each keyboard-like service. The
/// Mac uses `HIDUserKeyMapping`; tests use a fake.
protocol UserKeyMappingSystem: AnyObject {
    /// Changes once per boot (a record from another session is void).
    var session: String { get }
    /// Every keyboard-like service with every readable entry of its mapping
    /// (empty when it has none), or nil when any of them cannot be read.
    func readServices() -> [KeyMappingServiceID: [KeyMappingEntry]]?
    /// Re-read one service's mapping, take out `remove`, append `add` (see
    /// `SpecialKeyMapper.merge`) and write it back to that service only.
    /// False when it failed.
    func write(service: KeyMappingServiceID, remove: [KeyMappingEntry], add: [KeyMappingEntry]) -> Bool
    /// Call `changed` (on the main queue) after a keyboard-like service
    /// appears or goes away: a keyboard plugged in or reconnected gets the
    /// entries, and a shortcut that was off because of a keyboard that has
    /// been unplugged comes back (#19).
    func watchServices(_ changed: @escaping () -> Void)
}

/// Applies the plan: record first, then each service's mapping, then the
/// final record. After writing, every service is read back, and a service's
/// write counts only if it holds exactly what was planned.
final class SpecialKeyMappingController {
    private let system: UserKeyMappingSystem
    private let defaults: UserDefaults
    /// The F-key each key Voice Hub maps itself had in the last plan. While a
    /// slot records, a key's entry sends its recording target instead, so
    /// this is what keeps its F-key for it (taken by no other key) until
    /// recording ends. In memory only: a new launch plans as before.
    private var reserved: [SpecialKey: MappingFunctionKey] = [:]

    init(system: UserKeyMappingSystem, defaults: UserDefaults) {
        self.system = system
        self.defaults = defaults
    }

    /// Voice Hub's record for the services present now (a service that is
    /// gone took its mapping with it).
    private func owned(present current: [KeyMappingServiceID: [KeyMappingEntry]]) -> [KeyMappingServiceID: [KeyMappingEntry]] {
        SpecialKeyMappingRecord.load(from: defaults, session: system.session).filter { current[$0.key] != nil }
    }

    private func save(_ owned: [KeyMappingServiceID: [KeyMappingEntry]]) {
        SpecialKeyMappingRecord.save(owned, session: system.session, to: defaults)
    }

    /// The plan for `wanted`, without changing anything (to refuse a key
    /// before assigning it).
    func preview(wanted: [SpecialKey], busyKeyCodes: Set<UInt32>, recording: Bool = false) -> SpecialKeyMappingPlan {
        guard let current = system.readServices() else { return Self.unavailable(wanted) }
        return SpecialKeyMapper.plan(wanted: wanted, current: current, owned: owned(present: current),
                                     busyKeyCodes: busyKeyCodes, reserved: reserved, recording: recording)
    }

    /// Map `wanted` on every keyboard and drop Voice Hub's entries for every
    /// other key. A key whose entry did not land on every keyboard is off
    /// (`.unavailable`); a key no longer wanted whose entry could not be
    /// taken out of every keyboard is in `stillMapped` (#19). `recording`:
    /// a slot records, so every special key that can be is sent to its
    /// recording target (`SpecialKeyMapper.plan`); the next plan without it
    /// puts the assigned keys back on their F-keys and takes the others out.
    @discardableResult
    func apply(wanted: [SpecialKey], busyKeyCodes: Set<UInt32>, recording: Bool = false) -> SpecialKeyMappingPlan {
        let plan = plannedAndWritten(wanted: wanted, busyKeyCodes: busyKeyCodes, recording: recording)
        // A key whose write did not land (or could not be read) keeps its
        // reservation: its old entry may still be on those keyboards.
        var next = plan.keys.filter { !plan.reused.contains($0.key) }
        for (key, target) in reserved where next[key] == nil && plan.problems[key] == .unavailable {
            next[key] = target
        }
        reserved = next
        return plan
    }

    private func plannedAndWritten(wanted: [SpecialKey], busyKeyCodes: Set<UInt32>, recording: Bool) -> SpecialKeyMappingPlan {
        guard let current = system.readServices() else {
            // Nothing could be read, so nothing was taken out: a key no longer
            // wanted that the record names may still be mapped (#19).
            var plan = Self.unavailable(wanted)
            let recorded = Set(SpecialKeyMappingRecord.load(from: defaults, session: system.session).values.joined().map(\.src))
            plan.stillMapped = SpecialKey.allCases.filter { recorded.contains($0.hidUsage) && !wanted.contains($0) }
            return plan
        }
        let owned = owned(present: current)
        var plan = SpecialKeyMapper.plan(wanted: wanted, current: current, owned: owned, busyKeyCodes: busyKeyCodes,
                                         reserved: reserved, recording: recording)
        let stored = SpecialKeyMappingRecord.load(from: defaults, session: system.session)
        guard plan.needsWrite else {
            if plan.owned != stored { save(plan.owned) }
            return plan
        }
        save(plan.ownedWhileWriting)
        var failed = Set<KeyMappingServiceID>()
        for (service, change) in plan.changes.sorted(by: { $0.key < $1.key })
        where !system.write(service: service, remove: change.remove, add: change.add) {
            failed.insert(service)
        }
        let after = system.readServices()
        for (service, change) in plan.changes {
            guard let now = after?[service], change.add.allSatisfy(now.contains),
                  !change.remove.contains(where: now.contains) else {
                failed.insert(service)
                continue
            }
        }
        guard !failed.isEmpty else {
            save(plan.owned)
            return plan
        }
        // Not written everywhere (or not as planned): the record keeps naming
        // every entry that may be ours on a failed service, and a key that
        // needed a change there is off.
        var record = plan.owned
        for service in failed { record[service] = plan.ownedWhileWriting[service] }
        save(record)
        var stillMapped = Set<SpecialKey>()
        for service in failed {
            guard let change = plan.changes[service] else { continue }
            // A key no longer wanted whose entry is still on this keyboard
            // (or the mappings could not be read back): its macOS function
            // did not come back here (#19). A keyboard that is gone took the
            // entry with it.
            for entry in change.remove where after.map({ $0[service]?.contains(entry) ?? false }) ?? true {
                guard let key = SpecialKey.allCases.first(where: { $0.hidUsage == entry.src }),
                      !wanted.contains(key) else { continue }
                stillMapped.insert(key)
            }
            for entry in change.add + change.remove {
                guard let key = SpecialKey.allCases.first(where: { $0.hidUsage == entry.src }) else { continue }
                // Not sent to its recording target everywhere: a press is
                // refused like any plain key rather than taken for it.
                plan.recordable.remove(key)
                guard plan.keys[key] != nil else { continue }
                plan.keys[key] = nil
                plan.problems[key] = .unavailable
            }
        }
        plan.stillMapped = SpecialKey.allCases.filter(stillMapped.contains)
        return plan
    }

    /// Take every Voice Hub entry out of every keyboard's mapping (quit).
    /// True when none is left.
    @discardableResult
    func removeAll() -> Bool {
        apply(wanted: [], busyKeyCodes: [])
        return SpecialKeyMappingRecord.load(from: defaults, session: system.session).isEmpty
    }

    private static func unavailable(_ wanted: [SpecialKey]) -> SpecialKeyMappingPlan {
        var plan = SpecialKeyMappingPlan()
        for key in wanted { plan.problems[key] = .unavailable }
        return plan
    }
}

/// A refusal or warning about a special key, as a localization key whose
/// arguments are English names (localization keys themselves, such as
/// "Mic key" or an action title): Settings shows it localized, the command
/// line in English.
struct SpecialKeyMessage: Equatable {
    let format: String
    let args: [String]

    var english: String { String(format: format, arguments: args) }
    var localized: String {
        String(format: NSLocalizedString(format, comment: ""),
               arguments: args.map { NSLocalizedString($0, comment: "") })
    }

    /// The same wording Settings uses for other macro conflicts.
    static func alsoUsed(_ shown: String, by action: String) -> SpecialKeyMessage {
        SpecialKeyMessage(format: "%@ is also used by %@.", args: [shown, action])
    }

    /// Why `key` cannot be used. `shown` is the key's name as shown;
    /// `usedBy` names the action using the F-key of `.sendsKeyInUse`.
    static func problem(_ problem: SpecialKeyProblem, shown: String, usedBy: String?) -> SpecialKeyMessage {
        switch problem {
        case .noFreeKey:
            return SpecialKeyMessage(format: "No free F13–F20 key is left for %@. Clear a shortcut or key mapping that uses one.",
                                     args: [shown])
        case .remappedElsewhere:
            return SpecialKeyMessage(format: "%@ is already remapped by another key mapping on this Mac.", args: [shown])
        case .sendsKeyInUse(let target):
            return SpecialKeyMessage(format: "%@ already sends %@ on this Mac, and %@ uses that key.",
                                     args: [shown, target.name, usedBy ?? "another shortcut"])
        case .sendsSharedKey(let target):
            return SpecialKeyMessage(format: "%@ already sends %@ on this Mac, and another key mapping sends that key too.",
                                     args: [shown, target.name])
        case .unavailable:
            return SpecialKeyMessage(format: "Voice Hub could not change the key mapping for %@.", args: [shown])
        }
    }

    /// A special key taken out of a slot whose mapping is still on a keyboard
    /// that refused or ignored the removal (`stillMapped`, #19).
    static func stillMapped(shown: String) -> SpecialKeyMessage {
        SpecialKeyMessage(format: "%@ did not get its macOS function back on every keyboard: a keyboard kept Voice Hub's key mapping. Voice Hub tries again when a shortcut or keyboard changes, or when it opens.",
                          args: [shown])
    }

    /// A special key pressed with ⌘, ⌥, ⌃ or ⇧ while a slot records (#33).
    static func withModifiers(shown: String) -> SpecialKeyMessage {
        SpecialKeyMessage(format: "%@ is a one-press key. Press it on its own, without ⌘, ⌥, ⌃ or ⇧.", args: [shown])
    }

    /// A recording target pressed on its own on a Japanese (JIS) keyboard,
    /// where it may be a key of that keyboard (#33).
    static let chooseOnJISKeyboard = SpecialKeyMessage(
        format: "Add ⌘, ⌥ or ⌃. On a Japanese keyboard, choose the Mic, Do Not Disturb or Spotlight key under Special key.",
        args: [])
}
