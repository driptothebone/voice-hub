import Foundation

// Special top-row keys as one-press macro shortcuts (issue #6).
//
// The microphone, Do Not Disturb and Spotlight keys on recent Mac keyboards
// send a HID usage that macOS handles itself, never a key code, so Carbon
// `RegisterEventHotKey` cannot see them. Voice Hub maps such a key to a free
// F13–F20 key through the user key mapping (the `UserKeyMapping` property that
// `hidutil property --set` changes) and registers that F-key as usual.
//
// Everything in this file is pure Foundation (no IOKit), so the Linux tests run
// it: choosing a free F-key, reusing a mapping someone made by hand, merging
// into the current mapping, and adding or removing only Voice Hub's own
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
struct KeyMappingEntry: Hashable, Codable {
    var src: UInt64
    var dst: UInt64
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
    /// The key mapping could not be read or written.
    case unavailable
}

/// What to do to the current user key mapping, and the outcome per key.
struct SpecialKeyMappingPlan: Equatable {
    /// Keys ready to register, with the F-key each one sends.
    var keys: [SpecialKey: MappingFunctionKey] = [:]
    /// Keys that cannot be used now.
    var problems: [SpecialKey: SpecialKeyProblem] = [:]
    /// Voice Hub's own entries to take out of the mapping.
    var remove: [KeyMappingEntry] = []
    /// Voice Hub's own entries to put into the mapping.
    var add: [KeyMappingEntry] = []
    /// The record of Voice Hub's entries to save BEFORE writing the mapping:
    /// everything it owns before or after, so a crash between the two writes
    /// never leaves an entry of ours that the record does not name.
    var ownedWhileWriting: [KeyMappingEntry] = []
    /// The record to save once the mapping is written.
    var owned: [KeyMappingEntry] = []

    var needsWrite: Bool { !remove.isEmpty || !add.isEmpty }
}

enum SpecialKeyMapper {
    /// Plan the mapping for `wanted` (in Settings order).
    ///
    /// - `current`: the user key mapping now (every entry, whoever made it).
    /// - `owned`: Voice Hub's record of the entries it added. Only an entry
    ///   that is in both the record and the mapping, exactly, is Voice Hub's;
    ///   everything else is someone else's and is never changed.
    /// - `busyKeyCodes`: Carbon key codes other macros use (any modifiers). An
    ///   F-key among them is not free.
    ///
    /// For each key: an existing foreign mapping to an F13–F20 key is reused
    /// (the `hidutil` workaround); Voice Hub's own entry is kept while its
    /// F-key stays free; otherwise the first free F-key in `searchOrder` is
    /// taken. Free means: no other macro uses it, and no foreign entry sends
    /// to it or remaps it.
    static func plan(wanted: [SpecialKey], current: [KeyMappingEntry], owned: [KeyMappingEntry],
                     busyKeyCodes: Set<UInt32>) -> SpecialKeyMappingPlan {
        var wantedKeys: [SpecialKey] = []
        for key in wanted where !wantedKeys.contains(key) { wantedKeys.append(key) }

        let ownedSet = Set(owned)
        let ours = unique(current.filter { ownedSet.contains($0) })
        let foreign = current.filter { !ownedSet.contains($0) }
        let foreignTouched = Set(foreign.flatMap { [$0.src, $0.dst] })
        let busy = Set(MappingFunctionKey.allCases.filter { busyKeyCodes.contains($0.carbonKeyCode) })

        var plan = SpecialKeyMappingPlan()
        var taken = Set<MappingFunctionKey>()
        var ourEntries: [SpecialKey: KeyMappingEntry] = [:]
        var needsKey: [SpecialKey] = []

        func isFree(_ key: MappingFunctionKey) -> Bool {
            !busy.contains(key) && !taken.contains(key) && !foreignTouched.contains(key.hidUsage)
        }

        // Pass 1: foreign mappings of a wanted key win; they are reused or
        // block the key, and are never changed.
        for key in wantedKeys {
            guard let existing = foreign.first(where: { $0.src == key.hidUsage }) else {
                needsKey.append(key)
                continue
            }
            guard let target = MappingFunctionKey(hidUsage: existing.dst) else {
                plan.problems[key] = .remappedElsewhere
                continue
            }
            if busy.contains(target) || taken.contains(target) {
                plan.problems[key] = .sendsKeyInUse(target)
            } else {
                plan.keys[key] = target
                taken.insert(target)
            }
        }
        // Pass 2: keep Voice Hub's own entry while its F-key is still free.
        var rest: [SpecialKey] = []
        for key in needsKey {
            if let entry = ours.first(where: { $0.src == key.hidUsage }),
               let target = MappingFunctionKey(hidUsage: entry.dst), isFree(target) {
                plan.keys[key] = target
                taken.insert(target)
                ourEntries[key] = entry
            } else {
                rest.append(key)
            }
        }
        // Pass 3: a free F-key for each remaining key.
        for key in rest {
            guard let target = MappingFunctionKey.searchOrder.first(where: isFree) else {
                plan.problems[key] = .noFreeKey
                continue
            }
            plan.keys[key] = target
            taken.insert(target)
            ourEntries[key] = KeyMappingEntry(src: key.hidUsage, dst: target.hidUsage)
        }

        let newOwned = wantedKeys.compactMap { ourEntries[$0] }
        plan.owned = newOwned
        plan.remove = ours.filter { !newOwned.contains($0) }
        plan.add = newOwned.filter { !ours.contains($0) }
        plan.ownedWhileWriting = unique(ours + newOwned)
        return plan
    }

    /// The mapping without any of Voice Hub's entries (clear all, quit).
    static func planRemovingAll(current: [KeyMappingEntry], owned: [KeyMappingEntry]) -> SpecialKeyMappingPlan {
        plan(wanted: [], current: current, owned: owned, busyKeyCodes: [])
    }

    /// Apply `remove`/`add` to the raw mapping items, keeping every other
    /// item as it is and where it is (including items this code cannot read).
    /// An item is removed only when it reads as exactly one of `remove`;
    /// an entry in `add` is appended unless the mapping already holds it.
    static func merge<Item>(_ items: [Item], remove: [KeyMappingEntry], add: [KeyMappingEntry],
                            entry: (Item) -> KeyMappingEntry?, make: (KeyMappingEntry) -> Item) -> [Item] {
        let removing = Set(remove)
        var out = items.filter { item in entry(item).map { !removing.contains($0) } ?? true }
        let present = Set(out.compactMap(entry))
        for new in unique(add) where !present.contains(new) { out.append(make(new)) }
        return out
    }

    /// The special key a mapping makes send `keyCode` (an F13–F20 key), so
    /// pressing a mapped key while recording records the special key.
    static func specialKey(sending keyCode: UInt32, in entries: [KeyMappingEntry]) -> SpecialKey? {
        guard let target = MappingFunctionKey(carbonKeyCode: keyCode) else { return nil }
        for entry in entries where entry.dst == target.hidUsage {
            if let key = SpecialKey.allCases.first(where: { $0.hidUsage == entry.src }) { return key }
        }
        return nil
    }

    private static func unique(_ entries: [KeyMappingEntry]) -> [KeyMappingEntry] {
        var seen = Set<KeyMappingEntry>()
        return entries.filter { seen.insert($0).inserted }
    }
}

/// Voice Hub's record of the entries it added to the user key mapping, so it
/// adds and removes only those.
enum SpecialKeyMappingRecord {
    static let defaultsKey = "macros.specialKeyMappings"

    /// An unreadable record counts as empty: then nothing in the mapping is
    /// treated as Voice Hub's, so nothing is removed.
    static func load(from defaults: UserDefaults) -> [KeyMappingEntry] {
        guard let data = defaults.data(forKey: defaultsKey),
              let entries = try? JSONDecoder().decode([KeyMappingEntry].self, from: data) else { return [] }
        return entries
    }

    static func save(_ entries: [KeyMappingEntry], to defaults: UserDefaults) {
        if entries.isEmpty {
            defaults.removeObject(forKey: defaultsKey)
        } else if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: defaultsKey)
        }
    }
}

/// Reads and writes the user key mapping. The Mac uses `HIDUserKeyMapping`;
/// tests use a fake.
protocol UserKeyMappingSystem: AnyObject {
    /// Every readable entry of the current mapping (empty when there is
    /// none), or nil when the mapping cannot be read.
    func readEntries() -> [KeyMappingEntry]?
    /// Re-read the mapping, take out `remove`, append `add` (see
    /// `SpecialKeyMapper.merge`) and write it back. False when it failed.
    func write(remove: [KeyMappingEntry], add: [KeyMappingEntry]) -> Bool
}

/// Applies the plan: record first, then the mapping, then the final record.
/// After writing, the mapping is read back, and the write counts only if it
/// holds exactly what was planned.
final class SpecialKeyMappingController {
    private let system: UserKeyMappingSystem
    private let defaults: UserDefaults

    init(system: UserKeyMappingSystem, defaults: UserDefaults) {
        self.system = system
        self.defaults = defaults
    }

    /// The plan for `wanted`, without changing anything (to refuse a key
    /// before assigning it).
    func preview(wanted: [SpecialKey], busyKeyCodes: Set<UInt32>) -> SpecialKeyMappingPlan {
        guard let current = system.readEntries() else { return Self.unavailable(wanted) }
        return SpecialKeyMapper.plan(wanted: wanted, current: current,
                                     owned: SpecialKeyMappingRecord.load(from: defaults), busyKeyCodes: busyKeyCodes)
    }

    /// The special key the current mapping makes send `keyCode`, if any.
    func specialKey(sending keyCode: UInt32) -> SpecialKey? {
        system.readEntries().flatMap { SpecialKeyMapper.specialKey(sending: keyCode, in: $0) }
    }

    /// Map `wanted` and drop Voice Hub's entries for every other key.
    @discardableResult
    func apply(wanted: [SpecialKey], busyKeyCodes: Set<UInt32>) -> SpecialKeyMappingPlan {
        guard let current = system.readEntries() else { return Self.unavailable(wanted) }
        let owned = SpecialKeyMappingRecord.load(from: defaults)
        var plan = SpecialKeyMapper.plan(wanted: wanted, current: current, owned: owned, busyKeyCodes: busyKeyCodes)
        guard plan.needsWrite else {
            if plan.owned != owned { SpecialKeyMappingRecord.save(plan.owned, to: defaults) }
            return plan
        }
        SpecialKeyMappingRecord.save(plan.ownedWhileWriting, to: defaults)
        if system.write(remove: plan.remove, add: plan.add), let after = system.readEntries(),
           plan.add.allSatisfy(after.contains), !plan.remove.contains(where: after.contains) {
            SpecialKeyMappingRecord.save(plan.owned, to: defaults)
            return plan
        }
        // Not written (or not as planned): the record keeps naming every
        // entry that may be ours, and keys that needed a new entry are off.
        for entry in plan.add {
            guard let key = SpecialKey.allCases.first(where: { $0.hidUsage == entry.src }) else { continue }
            plan.keys[key] = nil
            plan.problems[key] = .unavailable
        }
        return plan
    }

    /// Take every Voice Hub entry out of the mapping (quit). True when none
    /// is left.
    @discardableResult
    func removeAll() -> Bool {
        apply(wanted: [], busyKeyCodes: [])
        return SpecialKeyMappingRecord.load(from: defaults).isEmpty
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
        case .unavailable:
            return SpecialKeyMessage(format: "Voice Hub could not change the key mapping for %@.", args: [shown])
        }
    }
}
