import Foundation
import XCTest
@testable import VoiceCore

/// Special top-row keys as macro shortcuts (#6): the pure rules for choosing
/// an F13–F20 key, reusing a hand-made mapping, and adding or removing only
/// Voice Hub's own entries in the user key mapping. Runs on Linux too.
final class SpecialKeyMappingTests: XCTestCase {
    // MARK: - Fixtures

    private let mic = SpecialKey.mic
    private let dnd = SpecialKey.doNotDisturb
    private let spotlight = SpecialKey.spotlight

    private func entry(_ key: SpecialKey, _ target: MappingFunctionKey) -> KeyMappingEntry {
        KeyMappingEntry(src: key.hidUsage, dst: target.hidUsage)
    }

    /// Caps Lock → Escape, the kind of mapping people make for themselves.
    private let capsToEscape = KeyMappingEntry(src: 0x7_0000_0039, dst: 0x7_0000_0029)

    /// A raw mapping item: a readable entry, or something this code cannot
    /// read (it must be kept exactly as it is).
    private enum Item: Equatable {
        case entry(KeyMappingEntry)
        case opaque(String)

        var entry: KeyMappingEntry? { if case .entry(let entry) = self { return entry } else { return nil } }
    }

    /// The first keyboard: the one the single-keyboard tests use.
    private static let keyboard: KeyMappingServiceID = 0x1000_0001
    /// A second keyboard, with a list of its own.
    private static let external: KeyMappingServiceID = 0x1000_0002
    private static let session = "boot-1"

    /// Each keyboard's user key mapping, in memory.
    private final class FakeKeyMapping: UserKeyMappingSystem {
        var services: [KeyMappingServiceID: [Item]]
        var readable = true
        /// Keyboards whose writes fail, or say they worked but change nothing.
        var failing: Set<KeyMappingServiceID> = []
        var ignoring: Set<KeyMappingServiceID> = []
        var writes = 0
        var writtenServices: [KeyMappingServiceID] = []
        var beforeWrite: (() -> Void)?
        var session = SpecialKeyMappingTests.session
        var watching: (() -> Void)?
        /// The whole-Mac mapping (`hidutil property --set` without
        /// `--matching`). Voice Hub never writes it.
        var systemWide: [KeyMappingEntry] = []

        init(_ items: [Item] = []) { services = [SpecialKeyMappingTests.keyboard: items] }
        init(services: [KeyMappingServiceID: [Item]]) { self.services = services }

        /// The first keyboard's list.
        var items: [Item] {
            get { services[SpecialKeyMappingTests.keyboard] ?? [] }
            set { services[SpecialKeyMappingTests.keyboard] = newValue }
        }
        var entries: [KeyMappingEntry] { items.compactMap(\.entry) }
        func entries(_ service: KeyMappingServiceID) -> [KeyMappingEntry] { (services[service] ?? []).compactMap(\.entry) }

        var failWrites: Bool {
            get { !failing.isEmpty }
            set { failing = newValue ? Set(services.keys) : [] }
        }
        var ignoreWrites: Bool {
            get { !ignoring.isEmpty }
            set { ignoring = newValue ? Set(services.keys) : [] }
        }

        func readServices() -> [KeyMappingServiceID: [KeyMappingEntry]]? {
            readable ? services.mapValues { $0.compactMap(\.entry) } : nil
        }

        func write(service: KeyMappingServiceID, remove: [KeyMappingEntry], add: [KeyMappingEntry]) -> Bool {
            writes += 1
            writtenServices.append(service)
            beforeWrite?()
            if failing.contains(service) { return false }
            if ignoring.contains(service) { return true }
            guard let items = services[service] else { return false }
            services[service] = SpecialKeyMapper.merge(items, remove: remove, add: add,
                                                       entry: { $0.entry }, make: { .entry($0) })
            return true
        }

        func readSystemWide() -> [KeyMappingEntry] { systemWide }

        /// A whole-Mac write, as `hidutil property --set` without
        /// `--matching` makes it: every keyboard's list is replaced.
        func setSystemWide(_ entries: [KeyMappingEntry]) {
            systemWide = entries
            for service in services.keys { services[service] = entries.map { .entry($0) } }
        }

        /// A restart: macOS clears every mapping and the boot session changes.
        func restart(_ session: String) {
            self.session = session
            systemWide = []
            for service in services.keys { services[service] = [] }
        }

        func watchServices(_ changed: @escaping () -> Void) { watching = changed }
    }

    /// The planner on the first keyboard alone.
    private func plan(wanted: [SpecialKey], current: [KeyMappingEntry], owned: [KeyMappingEntry],
                      busyKeyCodes: Set<UInt32>, lastKeys: [SpecialKey: MappingFunctionKey] = [:]) -> SpecialKeyMappingPlan {
        SpecialKeyMapper.plan(wanted: wanted, current: [Self.keyboard: current],
                              owned: owned.isEmpty ? [:] : [Self.keyboard: owned], busyKeyCodes: busyKeyCodes,
                              lastKeys: lastKeys)
    }

    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        let throwaway = ThrowawayDefaults.make("VoiceHub.SpecialKeyMappingTests")
        defaults = throwaway.0
        suite = throwaway.1
    }

    override func tearDown() {
        ThrowawayDefaults.remove(suite)
        defaults = nil
        super.tearDown()
    }

    /// Voice Hub's record for the first keyboard.
    private var record: [KeyMappingEntry] { records[Self.keyboard] ?? [] }
    private var records: [KeyMappingServiceID: [KeyMappingEntry]] {
        SpecialKeyMappingRecord.load(from: defaults, session: Self.session)
    }

    private func controller(_ system: FakeKeyMapping) -> SpecialKeyMappingController {
        SpecialKeyMappingController(system: system, defaults: defaults)
    }

    // MARK: - Keys

    func testKeysSendTheHIDUsagesFromTheIssue() {
        XCTAssertEqual(mic.hidUsage, 0xC_0000_00CF, "Consumer 0x0C / 0xCF Voice Command")
        XCTAssertEqual(dnd.hidUsage, 0x1_0000_009B, "Generic Desktop 0x01 / 0x9B System Do Not Disturb")
        XCTAssertEqual(spotlight.hidUsage, 0xC_0000_0221, "Consumer 0x0C / 0x221 AC Search")
        XCTAssertEqual(MappingFunctionKey.f13.hidUsage, 0x7_0000_0068)
        XCTAssertEqual(MappingFunctionKey.f18.hidUsage, 0x7_0000_006D, "the F18 of the hidutil workaround")
        XCTAssertEqual(MappingFunctionKey.f20.hidUsage, 0x7_0000_006F)
        XCTAssertEqual(MappingFunctionKey.allCases.map(\.name), ["F13", "F14", "F15", "F16", "F17", "F18", "F19", "F20"])
        XCTAssertEqual(Set(MappingFunctionKey.allCases.map(\.carbonKeyCode)).count, 8)
        for key in MappingFunctionKey.allCases {
            XCTAssertEqual(MappingFunctionKey(hidUsage: key.hidUsage), key)
            XCTAssertEqual(MappingFunctionKey(carbonKeyCode: key.carbonKeyCode), key)
        }
        XCTAssertEqual(MappingFunctionKey.searchOrder.last, .f16, "Voice Hub's default dictation key is tried last")
    }

    func testKeysAreNamedTheWayPeopleTypeThem() {
        for text in ["mic", "MIC", "microphone", "mic key", "Mic key", "mic_key", "mic-key"] {
            XCTAssertEqual(SpecialKey.named(text), .mic, text)
        }
        for text in ["dnd", "DND", "do not disturb", "Do Not Disturb key", "do-not-disturb"] {
            XCTAssertEqual(SpecialKey.named(text), .doNotDisturb, text)
        }
        for text in ["spotlight", "Spotlight key"] {
            XCTAssertEqual(SpecialKey.named(text), .spotlight, text)
        }
        for text in ["", "f18", "dictation", "key", "micro"] {
            XCTAssertNil(SpecialKey.named(text), text)
        }
        XCTAssertEqual(SpecialKey.allCases.map(\.rawValue), ["mic", "dnd", "spotlight"], "stored and typed names")
    }

    // MARK: - Plan

    func testAFreeKeyIsChosenAndOnlyOurEntryIsAdded() {
        let plan = plan(wanted: [mic], current: [capsToEscape], owned: [], busyKeyCodes: [])
        XCTAssertEqual(plan.keys, [mic: .f20])
        XCTAssertEqual(plan.add, [entry(mic, .f20)])
        XCTAssertEqual(plan.remove, [])
        XCTAssertEqual(plan.owned, [Self.keyboard: [entry(mic, .f20)]])
        XCTAssertEqual(plan.ownedWhileWriting, [Self.keyboard: [entry(mic, .f20)]])
        XCTAssertTrue(plan.problems.isEmpty)
    }

    func testFKeysOtherMacrosUseOrForeignMappingsTouchAreNotFree() {
        let f20Elsewhere = KeyMappingEntry(src: capsToEscape.src, dst: MappingFunctionKey.f20.hidUsage)
        let f19Remapped = KeyMappingEntry(src: MappingFunctionKey.f19.hidUsage, dst: capsToEscape.dst)
        let plan = plan(wanted: [mic, dnd, spotlight], current: [f20Elsewhere, f19Remapped], owned: [],
                                         busyKeyCodes: [MappingFunctionKey.f18.carbonKeyCode, 0x7A /* F1 */])
        XCTAssertEqual(plan.keys, [mic: .f17, dnd: .f15, spotlight: .f14])
        XCTAssertEqual(plan.add, [entry(mic, .f17), entry(dnd, .f15), entry(spotlight, .f14)])
    }

    func testAnExistingForeignMappingIsKept() throws {
        let system = FakeKeyMapping([.entry(capsToEscape), .opaque("someone else's"), .entry(entry(dnd, .f19))])
        let result = controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(result.keys, [mic: .f20])
        XCTAssertEqual(system.items, [.entry(capsToEscape), .opaque("someone else's"), .entry(entry(dnd, .f19)),
                                      .entry(entry(mic, .f20))], "foreign items stay as they are, where they are")
        XCTAssertEqual(record, [entry(mic, .f20)])

        controller(system).apply(wanted: [], busyKeyCodes: [])
        XCTAssertEqual(system.items, [.entry(capsToEscape), .opaque("someone else's"), .entry(entry(dnd, .f19))],
                       "clearing takes out only Voice Hub's entry")
        XCTAssertEqual(record, [])
    }

    func testTheWorkaroundsMappingIsReusedAndNeverRemoved() {
        let workaround = entry(mic, .f18)
        let system = FakeKeyMapping([.entry(workaround)])
        let result = controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(result.keys, [mic: .f18])
        XCTAssertEqual(system.writes, 0, "nothing to add")
        XCTAssertEqual(system.items, [.entry(workaround)], "no second mapping for the same key")
        XCTAssertEqual(record, [], "the workaround's mapping is not Voice Hub's")

        XCTAssertTrue(controller(system).removeAll())
        XCTAssertEqual(system.items, [.entry(workaround)], "quitting leaves the user's own mapping alone")
    }

    func testAWorkaroundMappingToAKeyAnotherMacroUsesBlocksTheKey() {
        let plan = plan(wanted: [mic], current: [entry(mic, .f18)], owned: [],
                                         busyKeyCodes: [MappingFunctionKey.f18.carbonKeyCode])
        XCTAssertEqual(plan.problems, [mic: .sendsKeyInUse(.f18)])
        XCTAssertEqual(plan.keys, [:])
        XCTAssertFalse(plan.needsWrite, "the user's mapping is never changed")
    }

    func testAForeignMappingThatSendsTheKeyElsewhereBlocksIt() {
        let elsewhere = KeyMappingEntry(src: mic.hidUsage, dst: capsToEscape.dst)
        let plan = plan(wanted: [mic, dnd], current: [elsewhere], owned: [], busyKeyCodes: [])
        XCTAssertEqual(plan.problems, [mic: .remappedElsewhere])
        XCTAssertEqual(plan.keys, [dnd: .f20])
        XCTAssertEqual(plan.add, [entry(dnd, .f20)])
    }

    func testNoFreeFKeyLeft() {
        let busy = Set(MappingFunctionKey.allCases.filter { $0 != .f13 }.map(\.carbonKeyCode))
        let system = FakeKeyMapping([.entry(capsToEscape)])
        let result = controller(system).apply(wanted: [mic, dnd], busyKeyCodes: busy)
        XCTAssertEqual(result.keys, [mic: .f13])
        XCTAssertEqual(result.problems, [dnd: .noFreeKey])
        XCTAssertEqual(system.items, [.entry(capsToEscape), .entry(entry(mic, .f13))])

        let full = plan(wanted: [spotlight], current: [],
                                         owned: [], busyKeyCodes: Set(MappingFunctionKey.allCases.map(\.carbonKeyCode)))
        XCTAssertEqual(full.problems, [spotlight: .noFreeKey])
        XCTAssertFalse(full.needsWrite)
    }

    func testOurEntryStaysPutAndMovesOnlyWhenItsKeyIsTaken() {
        let system = FakeKeyMapping()
        controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(system.entries, [entry(mic, .f20)])
        // Another key added later does not move the first one.
        controller(system).apply(wanted: [dnd, mic], busyKeyCodes: [])
        XCTAssertEqual(system.entries, [entry(mic, .f20), entry(dnd, .f19)])
        XCTAssertEqual(Set(record), [entry(mic, .f20), entry(dnd, .f19)])
        // A macro now uses F20 itself: the Mic key moves, nothing else does.
        let result = controller(system).apply(wanted: [dnd, mic], busyKeyCodes: [MappingFunctionKey.f20.carbonKeyCode])
        XCTAssertEqual(result.keys, [dnd: .f19, mic: .f18])
        XCTAssertEqual(system.entries, [entry(dnd, .f19), entry(mic, .f18)])
        XCTAssertEqual(Set(record), [entry(dnd, .f19), entry(mic, .f18)])
    }

    func testClearingOneKeyRemovesOnlyItsEntry() {
        let system = FakeKeyMapping([.entry(capsToEscape)])
        controller(system).apply(wanted: [mic, spotlight], busyKeyCodes: [])
        XCTAssertEqual(system.entries, [capsToEscape, entry(mic, .f20), entry(spotlight, .f19)])
        let result = controller(system).apply(wanted: [spotlight], busyKeyCodes: [])
        XCTAssertEqual(result.keys, [spotlight: .f19])
        XCTAssertEqual(system.entries, [capsToEscape, entry(spotlight, .f19)])
        XCTAssertEqual(record, [entry(spotlight, .f19)])
    }

    func testQuitRemovesOurEntriesAndRelaunchPutsThemBack() {
        let system = FakeKeyMapping([.entry(capsToEscape), .entry(entry(dnd, .f18))])
        controller(system).apply(wanted: [mic, dnd], busyKeyCodes: [])
        XCTAssertEqual(system.entries, [capsToEscape, entry(dnd, .f18), entry(mic, .f20)])

        XCTAssertTrue(controller(system).removeAll(), "quit")
        XCTAssertEqual(system.entries, [capsToEscape, entry(dnd, .f18)], "the keys work as macOS keys again")
        XCTAssertEqual(record, [])

        // Relaunch: a new controller over the same saved record.
        let relaunched = controller(system).apply(wanted: [mic, dnd], busyKeyCodes: [])
        XCTAssertEqual(relaunched.keys, [mic: .f20, dnd: .f18])
        XCTAssertEqual(system.entries, [capsToEscape, entry(dnd, .f18), entry(mic, .f20)])
        XCTAssertEqual(record, [entry(mic, .f20)])
    }

    func testAfterACrashOurLeftoverEntryIsRecognisedAndCleaned() {
        let system = FakeKeyMapping([.entry(capsToEscape)])
        controller(system).apply(wanted: [mic], busyKeyCodes: [])
        // Voice Hub crashed (no quit): the entry is still there. The next
        // launch no longer wants the key (it was cleared in another way).
        controller(system).apply(wanted: [], busyKeyCodes: [])
        XCTAssertEqual(system.entries, [capsToEscape])
        XCTAssertEqual(record, [])
    }

    func testTheRecordNamesTheNewEntryBeforeTheMappingIsWritten() {
        let system = FakeKeyMapping()
        controller(system).apply(wanted: [mic], busyKeyCodes: [])
        var seenAtWrite: [KeyMappingEntry] = []
        system.beforeWrite = { seenAtWrite = self.record }
        controller(system).apply(wanted: [mic], busyKeyCodes: [MappingFunctionKey.f20.carbonKeyCode])
        XCTAssertEqual(Set(seenAtWrite), [entry(mic, .f20), entry(mic, .f19)],
                       "a crash during the write leaves a record naming both old and new entries")
        XCTAssertEqual(record, [entry(mic, .f19)])
        XCTAssertEqual(system.entries, [entry(mic, .f19)])

        // Crash right after the record was saved, before the write: the next
        // launch drops the record entry that never reached the mapping.
        system.beforeWrite = nil
        SpecialKeyMappingRecord.save([Self.keyboard: [entry(mic, .f19), entry(dnd, .f17)]], session: Self.session, to: defaults)
        controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(record, [entry(mic, .f19)])
        XCTAssertEqual(system.entries, [entry(mic, .f19)])
    }

    func testAnUnreadableMappingChangesNothing() {
        let system = FakeKeyMapping([.entry(capsToEscape)])
        system.readable = false
        let result = controller(system).apply(wanted: [mic, dnd], busyKeyCodes: [])
        XCTAssertEqual(result.problems, [mic: .unavailable, dnd: .unavailable])
        XCTAssertEqual(result.keys, [:])
        XCTAssertEqual(system.writes, 0)
        XCTAssertEqual(controller(system).preview(wanted: [spotlight], busyKeyCodes: []).problems, [spotlight: .unavailable])
    }

    func testAFailedWriteLeavesTheKeyOffAndTheRecordCautious() {
        let system = FakeKeyMapping([.entry(capsToEscape)])
        system.failWrites = true
        let result = controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(result.keys, [:])
        XCTAssertEqual(result.problems, [mic: .unavailable])
        XCTAssertEqual(system.entries, [capsToEscape])
        XCTAssertEqual(record, [entry(mic, .f20)], "may be ours: the record keeps naming it")
        XCTAssertTrue(controller(system).removeAll(), "it never reached the mapping, so the record is cleaned")
        XCTAssertEqual(system.writes, 1, "and nothing is written for it")
        XCTAssertEqual(record, [])
    }

    func testAFailedRemovalAtQuitIsReportedAndRetriedNextTime() {
        let system = FakeKeyMapping([.entry(capsToEscape)])
        controller(system).apply(wanted: [mic], busyKeyCodes: [])
        system.failWrites = true
        XCTAssertFalse(controller(system).removeAll())
        XCTAssertEqual(system.entries, [capsToEscape, entry(mic, .f20)])
        XCTAssertEqual(record, [entry(mic, .f20)], "still named as Voice Hub's")
        system.failWrites = false
        XCTAssertTrue(controller(system).removeAll())
        XCTAssertEqual(system.entries, [capsToEscape])
    }

    func testAWriteThatDidNotLandCountsAsFailed() {
        let system = FakeKeyMapping()
        system.ignoreWrites = true
        let result = controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(result.problems, [mic: .unavailable])
        XCTAssertEqual(result.keys, [:])
    }

    func testPreviewChangesNothing() {
        let system = FakeKeyMapping([.entry(capsToEscape)])
        let plan = controller(system).preview(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(plan.keys, [mic: .f20])
        XCTAssertEqual(system.writes, 0)
        XCTAssertEqual(record, [])
    }

    func testAnEntryLikeOursButNotInTheRecordIsForeign() {
        // Someone ran the workaround with the very entry Voice Hub would add.
        let system = FakeKeyMapping([.entry(entry(mic, .f20))])
        controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(record, [])
        controller(system).apply(wanted: [], busyKeyCodes: [])
        XCTAssertEqual(system.entries, [entry(mic, .f20)], "never removed")
    }

    func testOurEntryReplacedByTheUserIsNotOursAnyMore() {
        let system = FakeKeyMapping()
        controller(system).apply(wanted: [mic], busyKeyCodes: [])
        // The user replaced the whole mapping by hand (hidutil --set), with
        // the Mic key going to F15.
        system.items = [.entry(entry(mic, .f15))]
        let result = controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(result.keys, [mic: .f15], "reused")
        XCTAssertEqual(record, [], "the old record entry is gone from the mapping, so it is dropped")
        XCTAssertTrue(controller(system).removeAll())
        XCTAssertEqual(system.entries, [entry(mic, .f15)])
    }

    func testAnUnreadableRecordTreatsEverythingAsForeign() {
        defaults.set(Data("not json".utf8), forKey: SpecialKeyMappingRecord.defaultsKey)
        XCTAssertEqual(record, [])
        let system = FakeKeyMapping([.entry(entry(mic, .f20))])
        controller(system).removeAll()
        XCTAssertEqual(system.entries, [entry(mic, .f20)], "nothing is removed that is not proven Voice Hub's")
    }

    func testDuplicateWantedKeysMapOnce() {
        let plan = plan(wanted: [mic, mic], current: [], owned: [], busyKeyCodes: [])
        XCTAssertEqual(plan.add, [entry(mic, .f20)])
    }

    // MARK: - Several keyboards (review 2)

    /// F19 → F20 for one keyboard only (`hidutil --matching`), the remap a
    /// whole-Mac write used to wipe.
    private let perKeyboardRemap = KeyMappingEntry(src: MappingFunctionKey.f19.hidUsage, dst: MappingFunctionKey.f20.hidUsage)

    /// Review 2's blocking finding: a remap made for one keyboard stays, in
    /// place, through assign, clear and quit; Voice Hub adds and removes only
    /// its own entry, on each keyboard's own list.
    func testAPerKeyboardRemapSurvivesAssignClearAndQuit() {
        let system = FakeKeyMapping(services: [Self.keyboard: [.entry(capsToEscape)],
                                               Self.external: [.opaque("theirs"), .entry(perKeyboardRemap)]])
        let assigned = controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(assigned.keys, [mic: .f18], "F20 and F19 are touched by the external keyboard's remap")
        XCTAssertEqual(system.entries(Self.keyboard), [capsToEscape, entry(mic, .f18)])
        XCTAssertEqual(system.services[Self.external], [.opaque("theirs"), .entry(perKeyboardRemap), .entry(entry(mic, .f18))],
                       "the external keyboard's own list is kept, in place")
        XCTAssertEqual(records, [Self.keyboard: [entry(mic, .f18)], Self.external: [entry(mic, .f18)]])

        controller(system).apply(wanted: [], busyKeyCodes: [])
        XCTAssertEqual(system.entries(Self.keyboard), [capsToEscape], "clear")
        XCTAssertEqual(system.services[Self.external], [.opaque("theirs"), .entry(perKeyboardRemap)], "clear")
        XCTAssertEqual(records, [:])

        controller(system).apply(wanted: [mic, spotlight], busyKeyCodes: [])
        XCTAssertTrue(controller(system).removeAll(), "quit")
        XCTAssertEqual(system.entries(Self.keyboard), [capsToEscape])
        XCTAssertEqual(system.services[Self.external], [.opaque("theirs"), .entry(perKeyboardRemap)])
    }

    /// Review 2, follow-up 2: a keyboard plugged in (or reconnected) starts
    /// without Voice Hub's entry; planning again adds it there and only there.
    /// A keyboard that is gone drops out of the record.
    func testANewlyAttachedKeyboardGetsTheEntry() {
        let system = FakeKeyMapping(services: [Self.keyboard: []])
        controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(system.entries(Self.keyboard), [entry(mic, .f20)])

        system.services[Self.external] = [.entry(capsToEscape)]
        system.writtenServices = []
        let replanned = controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(replanned.keys, [mic: .f20], "the same F-key, so the hot key stays")
        XCTAssertEqual(system.writtenServices, [Self.external], "the other keyboard is not written again")
        XCTAssertEqual(system.entries(Self.external), [capsToEscape, entry(mic, .f20)])
        XCTAssertEqual(records, [Self.keyboard: [entry(mic, .f20)], Self.external: [entry(mic, .f20)]])

        system.services[Self.keyboard] = nil
        controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(records, [Self.external: [entry(mic, .f20)]])
    }

    /// A newly attached keyboard whose own list uses Voice Hub's F-key moves
    /// the key to a free one on every keyboard.
    func testANewKeyboardUsingOurFKeyMovesTheKeyEverywhere() {
        let system = FakeKeyMapping(services: [Self.keyboard: []])
        controller(system).apply(wanted: [mic], busyKeyCodes: [])
        system.services[Self.external] = [.entry(perKeyboardRemap)]
        let result = controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(result.keys, [mic: .f18])
        XCTAssertEqual(system.entries(Self.keyboard), [entry(mic, .f18)])
        XCTAssertEqual(system.entries(Self.external), [perKeyboardRemap, entry(mic, .f18)])
    }

    /// The workaround made for one keyboard only is reused, left alone, and
    /// the other keyboards send the same F-key through Voice Hub's entry.
    func testOneKeyboardsWorkaroundIsReusedAndTheOthersFollow() {
        let workaround = entry(mic, .f18)
        let system = FakeKeyMapping(services: [Self.keyboard: [.entry(workaround)], Self.external: []])
        let result = controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(result.keys, [mic: .f18])
        XCTAssertEqual(system.entries(Self.keyboard), [workaround])
        XCTAssertEqual(system.entries(Self.external), [workaround])
        XCTAssertEqual(records, [Self.external: [workaround]], "only the entry Voice Hub added is its own")

        XCTAssertTrue(controller(system).removeAll())
        XCTAssertEqual(system.entries(Self.keyboard), [workaround], "the user's own entry stays")
        XCTAssertEqual(system.entries(Self.external), [])
    }

    func testKeyboardsSendingTheKeyToDifferentKeysBlockIt() {
        let system = FakeKeyMapping(services: [Self.keyboard: [.entry(entry(mic, .f18))],
                                               Self.external: [.entry(entry(mic, .f17))]])
        let result = controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(result.problems, [mic: .remappedElsewhere])
        XCTAssertEqual(system.writes, 0, "neither keyboard's mapping is changed")
    }

    /// The same entry on one keyboard is Voice Hub's (recorded there) and on
    /// another the user's: removing ours leaves theirs.
    func testOwnershipIsPerKeyboard() {
        let system = FakeKeyMapping(services: [Self.keyboard: [], Self.external: []])
        controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(records, [Self.keyboard: [entry(mic, .f20)], Self.external: [entry(mic, .f20)]])
        // The external keyboard is unplugged; when it comes back, someone has
        // set the same entry on it by hand.
        system.services[Self.external] = nil
        controller(system).apply(wanted: [mic], busyKeyCodes: [])
        system.services[Self.external + 1] = [.entry(entry(mic, .f20))]
        XCTAssertTrue(controller(system).removeAll())
        XCTAssertEqual(system.entries(Self.keyboard), [])
        XCTAssertEqual(system.entries(Self.external + 1), [entry(mic, .f20)], "not Voice Hub's on that keyboard")
    }

    /// Review 2, follow-up 1: one keyboard ignores the write. The key is off
    /// (so the app refuses the assignment), the record keeps naming what may
    /// be ours there, and planning without the key cleans the other keyboard.
    func testAWriteThatDoesNotLandOnOneKeyboardTurnsTheKeyOff() {
        let system = FakeKeyMapping(services: [Self.keyboard: [.entry(capsToEscape)], Self.external: [.entry(perKeyboardRemap)]])
        system.ignoring = [Self.external]
        let result = controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(result.keys, [:])
        XCTAssertEqual(result.problems, [mic: .unavailable])
        XCTAssertEqual(records, [Self.keyboard: [entry(mic, .f18)], Self.external: [entry(mic, .f18)]])

        // The app keeps the previous binding (no special key) and plans again.
        system.ignoring = []
        controller(system).apply(wanted: [], busyKeyCodes: [])
        XCTAssertEqual(system.entries(Self.keyboard), [capsToEscape])
        XCTAssertEqual(system.entries(Self.external), [perKeyboardRemap])
        XCTAssertEqual(records, [:])
    }

    func testAKeyboardThatCannotBeReadChangesNothing() {
        let system = FakeKeyMapping(services: [Self.keyboard: [], Self.external: []])
        system.readable = false
        XCTAssertEqual(controller(system).preview(wanted: [mic], busyKeyCodes: []).problems, [mic: .unavailable])
        XCTAssertEqual(controller(system).apply(wanted: [mic], busyKeyCodes: []).problems, [mic: .unavailable])
        XCTAssertEqual(system.writes, 0)
    }

    /// macOS clears every key mapping at restart, and registry IDs are only
    /// unique within a boot: a record from another boot names nothing.
    func testARecordFromAnotherBootIsVoid() {
        SpecialKeyMappingRecord.save([Self.keyboard: [entry(mic, .f20)]], session: "boot-0", to: defaults)
        XCTAssertEqual(records, [:])
        let system = FakeKeyMapping([.entry(entry(mic, .f20))])
        XCTAssertTrue(controller(system).removeAll())
        XCTAssertEqual(system.entries, [entry(mic, .f20)], "someone else's entry with the same ID after a restart")
    }

    /// The owner's MacBook: Mic key chosen while a login item re-applies the
    /// workaround (Mic → F18, Do Not Disturb → F19) for the whole Mac at every
    /// login. After a restart the login item and Voice Hub start in either
    /// order. The key must stay on F18 both ways: with a fresh F-key (F20),
    /// the login item's later write would send the key to F18 while Voice
    /// Hub listened on F20, and nothing would notice.
    func testAfterARestartTheKeyKeepsItsFKeyWhicheverStartsFirst() {
        let loginItem = [entry(mic, .f18), entry(dnd, .f19)]
        let system = FakeKeyMapping(services: [Self.keyboard: [], Self.external: []])
        system.setSystemWide(loginItem)
        let chosen = controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(chosen.keys, [mic: .f18], "the workaround's F18 is reused")
        let saved = [mic: MappingFunctionKey.f18]   // the shortcut's saved F-key

        // Restart, Voice Hub first: the mapping is empty.
        system.restart("boot-2")
        let first = controller(system).apply(wanted: [mic], busyKeyCodes: [], lastKeys: saved)
        XCTAssertEqual(first.keys, [mic: .f18], "the same F-key as before the restart, not F20")
        XCTAssertEqual(system.entries, [entry(mic, .f18)])
        // Then the login item rewrites the whole Mac's mapping.
        system.setSystemWide(loginItem)
        let afterLoginItem = controller(system).apply(wanted: [mic], busyKeyCodes: [], lastKeys: saved)
        XCTAssertEqual(afterLoginItem.keys, [mic: .f18], "the key still sends the F-key Voice Hub registered")

        // Restart, login item first: its F18 is reused, as before.
        system.restart("boot-3")
        system.setSystemWide(loginItem)
        XCTAssertEqual(controller(system).apply(wanted: [mic], busyKeyCodes: [], lastKeys: saved).keys, [mic: .f18])

        // The login item removed, then a restart: Voice Hub alone, still F18,
        // and quitting takes its own entry out.
        system.restart("boot-4")
        XCTAssertEqual(controller(system).apply(wanted: [mic], busyKeyCodes: [], lastKeys: saved).keys, [mic: .f18])
        XCTAssertEqual(system.entries, [entry(mic, .f18)])
        XCTAssertEqual(system.entries(Self.external), [entry(mic, .f18)])
        XCTAssertTrue(controller(system).removeAll(), "quit")
        XCTAssertEqual(system.entries, [])
        XCTAssertEqual(system.entries(Self.external), [])
    }

    /// Review of #15: Voice Hub starts first after a restart and adds Mic →
    /// F18 on every keyboard; the login item then writes the same entry for
    /// the whole Mac. That entry is the login item's now: clearing the slot
    /// or quitting Voice Hub must leave it, on every keyboard, in both orders.
    func testClearingOrQuittingLeavesTheLoginItemsRemapWhicheverStartsFirst() {
        let loginItem = [entry(mic, .f18), entry(dnd, .f19)]
        let saved = [mic: MappingFunctionKey.f18]
        let voiceHubFirst: (FakeKeyMapping) -> Void = { system in
            XCTAssertEqual(self.controller(system).apply(wanted: [self.mic], busyKeyCodes: [], lastKeys: saved).keys,
                           [self.mic: .f18])
            system.setSystemWide(loginItem)
            XCTAssertEqual(self.controller(system).apply(wanted: [self.mic], busyKeyCodes: [], lastKeys: saved).keys,
                           [self.mic: .f18])
        }
        let loginItemFirst: (FakeKeyMapping) -> Void = { system in
            system.setSystemWide(loginItem)
            XCTAssertEqual(self.controller(system).apply(wanted: [self.mic], busyKeyCodes: [], lastKeys: saved).keys,
                           [self.mic: .f18])
        }
        for (order, start) in [("Voice Hub first", voiceHubFirst), ("login item first", loginItemFirst)] {
            for ending in ["clear", "quit"] {
                defaults.removeObject(forKey: SpecialKeyMappingRecord.defaultsKey)
                let system = FakeKeyMapping(services: [Self.keyboard: [], Self.external: []])
                start(system)
                let writes = system.writes
                if ending == "clear" {
                    let cleared = controller(system).apply(wanted: [], busyKeyCodes: [])
                    XCTAssertEqual(cleared.stillMapped, [], "\(order), \(ending): nothing of Voice Hub's is left")
                } else {
                    XCTAssertTrue(controller(system).removeAll(), "\(order), \(ending)")
                }
                XCTAssertEqual(system.entries, loginItem, "\(order), \(ending): the login item's remap stays")
                XCTAssertEqual(system.entries(Self.external), loginItem, "\(order), \(ending): on every keyboard")
                XCTAssertEqual(system.writes, writes, "\(order), \(ending): nothing written")
                XCTAssertEqual(records, [:], "\(order), \(ending): Voice Hub owns nothing")
            }
        }
    }

    /// Review of #15, follow-up: a key just picked carries the first F-key
    /// tried (F20) as its last F-key. It must not take F20 from a key that
    /// is working on it; with no free F-key left, the new key is refused.
    func testAKeyJustPickedNeverTakesTheFKeyOfAWorkingKey() {
        let system = FakeKeyMapping()
        XCTAssertEqual(controller(system).apply(wanted: [mic], busyKeyCodes: []).keys, [mic: .f20])
        // Do Not Disturb picked in an earlier slot: it comes first in Settings order.
        let placeholder = MappingFunctionKey.searchOrder[0]
        let both = controller(system).preview(wanted: [dnd, mic], busyKeyCodes: [],
                                              lastKeys: [dnd: placeholder, mic: .f20])
        XCTAssertEqual(both.keys, [mic: .f20, dnd: .f19], "the Mic key keeps F20")
        let othersBusy = Set(MappingFunctionKey.allCases.filter { $0 != .f20 }.map(\.carbonKeyCode))
        let full = controller(system).apply(wanted: [dnd, mic], busyKeyCodes: othersBusy,
                                            lastKeys: [dnd: placeholder, mic: .f20])
        XCTAssertEqual(full.keys, [mic: .f20], "the working key keeps working")
        XCTAssertEqual(full.problems, [dnd: .noFreeKey], "the new key is refused")
        XCTAssertEqual(system.entries, [entry(mic, .f20)])
    }

    /// The saved F-key is only a preference: taken by another macro, by a
    /// mapping someone made, or by another special key, it gives way.
    func testTheLastFKeyIsKeptOnlyWhileItIsFree() {
        let f18 = MappingFunctionKey.f18
        XCTAssertEqual(plan(wanted: [mic], current: [], owned: [], busyKeyCodes: [], lastKeys: [mic: f18]).keys,
                       [mic: f18])
        XCTAssertEqual(plan(wanted: [mic], current: [], owned: [], busyKeyCodes: [f18.carbonKeyCode],
                            lastKeys: [mic: f18]).keys, [mic: .f20], "a macro uses F18")
        let f19ToF18 = KeyMappingEntry(src: MappingFunctionKey.f19.hidUsage, dst: f18.hidUsage)
        XCTAssertEqual(plan(wanted: [mic], current: [f19ToF18], owned: [], busyKeyCodes: [],
                            lastKeys: [mic: f18]).keys, [mic: .f20], "another mapping sends F18")
        XCTAssertEqual(plan(wanted: [dnd, mic], current: [entry(dnd, f18)], owned: [], busyKeyCodes: [],
                            lastKeys: [mic: f18]).keys, [dnd: f18, mic: .f20], "the workaround of another key wins")
        // Voice Hub's own entry, still there this boot, comes first.
        XCTAssertEqual(plan(wanted: [mic], current: [entry(mic, .f17)], owned: [entry(mic, .f17)], busyKeyCodes: [],
                            lastKeys: [mic: f18]).keys, [mic: .f17])
    }

    // MARK: - Several keyboards: #19

    /// #19, 1: keyboard 1 has the workaround (Mic → F18), keyboard 2 sends
    /// F19 → F18. Reusing F18 would let F19 on keyboard 2 fire the Mic key's
    /// macro, so the key is refused, the way the free-key search rules out
    /// an F-key a foreign mapping sends to. Nothing is written.
    func testReusingAWorkaroundIsRefusedWhenAnotherMappingSendsItsFKey() {
        let workaround = entry(mic, .f18)
        let f19ToF18 = KeyMappingEntry(src: MappingFunctionKey.f19.hidUsage, dst: MappingFunctionKey.f18.hidUsage)
        let system = FakeKeyMapping(services: [Self.keyboard: [.entry(workaround)], Self.external: [.entry(f19ToF18)]])
        XCTAssertEqual(controller(system).preview(wanted: [mic], busyKeyCodes: []).problems, [mic: .sendsSharedKey(.f18)],
                       "Settings and the CLI refuse it before assigning")
        let result = controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(result.problems, [mic: .sendsSharedKey(.f18)])
        XCTAssertEqual(result.keys, [:])
        XCTAssertEqual(system.writes, 0, "neither keyboard's mapping is changed")
        XCTAssertEqual(records, [:])

        // The same on one keyboard.
        let one = plan(wanted: [mic], current: [workaround, f19ToF18], owned: [], busyKeyCodes: [])
        XCTAssertEqual(one.problems, [mic: .sendsSharedKey(.f18)])

        // Two special keys sent to the same F-key: either would fire the
        // other's macro, so neither is reused.
        let both = SpecialKeyMapper.plan(wanted: [mic, dnd], current: [Self.keyboard: [workaround], Self.external: [entry(dnd, .f18)]],
                                         owned: [:], busyKeyCodes: [])
        XCTAssertEqual(both.problems, [mic: .sendsSharedKey(.f18), dnd: .sendsSharedKey(.f18)])
        XCTAssertEqual(both.keys, [:])

        // The same key sent to F18 on both keyboards is one mapping, reused.
        let same = SpecialKeyMapper.plan(wanted: [mic], current: [Self.keyboard: [workaround], Self.external: [workaround]],
                                         owned: [:], busyKeyCodes: [])
        XCTAssertEqual(same.keys, [mic: .f18])
        XCTAssertEqual(same.problems, [:])

        // A mapping that only remaps F18 itself (sends it elsewhere) is not
        // another key sending F18: the workaround is still reused.
        let f18Away = KeyMappingEntry(src: MappingFunctionKey.f18.hidUsage, dst: capsToEscape.dst)
        XCTAssertEqual(plan(wanted: [mic], current: [workaround, f18Away], owned: [], busyKeyCodes: []).keys, [mic: .f18])
    }

    /// #19, 2: a keyboard that sends the Mic key elsewhere turned the
    /// shortcut off when it arrived. Once it is unplugged, planning again
    /// (the HID layer now watches removals too) brings the shortcut back on
    /// the remaining keyboard's workaround, with nothing to write.
    func testUnpluggingTheKeyboardThatKeptAKeyOffBringsItBack() {
        let system = FakeKeyMapping(services: [Self.keyboard: [.entry(entry(mic, .f18))]])
        XCTAssertEqual(controller(system).apply(wanted: [mic], busyKeyCodes: []).keys, [mic: .f18])

        system.services[Self.external] = [.entry(entry(mic, .f17))]
        let attached = controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(attached.problems, [mic: .remappedElsewhere], "remapped elsewhere: the shortcut is off")

        system.services[Self.external] = nil
        let removed = controller(system).apply(wanted: [mic], busyKeyCodes: [])
        XCTAssertEqual(removed.keys, [mic: .f18], "back on")
        XCTAssertEqual(removed.problems, [:])
        XCTAssertEqual(system.writes, 0)
    }

    /// #19, 2: the HID layer calls back when a keyboard-like service goes
    /// away as well as when one appears; both arm their notification. (Read
    /// from the source: IOKit is not on Linux. The notification itself is
    /// checked on a Mac.)
    func testTheHIDLayerWatchesKeyboardsGoingAwayToo() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VoiceCore/HIDUserKeyMapping.swift"), encoding: .utf8)
        let watch = try XCTUnwrap(source.range(of: "func watchServices(").flatMap { start in
            source.range(of: "\n    }\n", range: start.upperBound..<source.endIndex).map { String(source[start.upperBound..<$0.lowerBound]) }
        })
        for notification in ["kIOFirstMatchNotification", "kIOTerminatedNotification"] {
            XCTAssertTrue(watch.contains("IOServiceAddMatchingNotification(port, \(notification), IOServiceMatching(\"IOHIDEventService\"),"),
                          notification)
        }
        XCTAssertTrue(watch.contains("&addedIterator") && watch.contains("_ = Self.drain(addedIterator)"))
        XCTAssertTrue(watch.contains("&removedIterator") && watch.contains("_ = Self.drain(removedIterator)"),
                      "the removal notification is armed")
        XCTAssertTrue(source.contains("if removedIterator != 0 { IOObjectRelease(removedIterator) }"))
    }

    /// #19, 3: clearing the Mic key while the second keyboard ignores the
    /// removal. The clear goes through, the record keeps the entry for a
    /// retry, and the plan says the key is still mapped (Settings and the
    /// CLI report it). The next plan with that keyboard working cleans it.
    func testAClearThatOneKeyboardIgnoresIsReported() {
        let system = FakeKeyMapping(services: [Self.keyboard: [.entry(capsToEscape)], Self.external: [.entry(perKeyboardRemap)]])
        XCTAssertEqual(controller(system).apply(wanted: [mic], busyKeyCodes: []).keys, [mic: .f18])

        system.ignoring = [Self.external]
        let cleared = controller(system).apply(wanted: [], busyKeyCodes: [])
        XCTAssertEqual(cleared.stillMapped, [mic])
        XCTAssertEqual(cleared.problems, [:], "nothing wanted is refused")
        XCTAssertEqual(system.entries(Self.keyboard), [capsToEscape])
        XCTAssertEqual(system.entries(Self.external), [perKeyboardRemap, entry(mic, .f18)], "still remapped there")
        XCTAssertEqual(records, [Self.external: [entry(mic, .f18)]], "kept for a retry")

        // Replacing the key with another one: the old key is still mapped,
        // and the new one, which did not land there, is off.
        let replaced = controller(system).apply(wanted: [dnd], busyKeyCodes: [])
        XCTAssertEqual(replaced.stillMapped, [mic])
        XCTAssertEqual(replaced.problems, [dnd: .unavailable])

        // Quit: reported as not removed, retried at the next launch.
        XCTAssertFalse(controller(system).removeAll())

        system.ignoring = []
        let retried = controller(system).apply(wanted: [], busyKeyCodes: [])
        XCTAssertEqual(retried.stillMapped, [])
        XCTAssertEqual(system.entries(Self.external), [perKeyboardRemap])
        XCTAssertEqual(records, [:])
    }

    /// #19, 3: a refused write, or mappings that cannot be read back, count
    /// as not removed; a keyboard unplugged meanwhile took the entry with it.
    func testAClearIsReportedWhenTheRemovalFailsOrCannotBeChecked() {
        let system = FakeKeyMapping(services: [Self.keyboard: [], Self.external: []])
        controller(system).apply(wanted: [mic, spotlight], busyKeyCodes: [])
        system.failing = [Self.external]
        XCTAssertEqual(controller(system).apply(wanted: [spotlight], busyKeyCodes: []).stillMapped, [mic])

        system.failing = []
        system.readable = false
        XCTAssertEqual(controller(system).apply(wanted: [], busyKeyCodes: []).stillMapped, [mic, spotlight],
                       "nothing could be read, so nothing was taken out")

        system.readable = true
        system.ignoring = [Self.external]
        system.beforeWrite = { system.services[Self.external] = nil }
        XCTAssertEqual(controller(system).apply(wanted: [], busyKeyCodes: []).stillMapped, [],
                       "the keyboard is gone, and its entry with it")
        system.beforeWrite = nil
        XCTAssertEqual(controller(system).apply(wanted: [], busyKeyCodes: []).stillMapped, [])
        XCTAssertEqual(records, [:])
    }

    // MARK: - Merge and lookup

    func testMergeRemovesOnlyExactEntriesAndKeepsEverythingElse() {
        let items: [Item] = [.opaque("x"), .entry(capsToEscape), .entry(entry(mic, .f20)), .entry(entry(mic, .f19))]
        let merged = SpecialKeyMapper.merge(items, remove: [entry(mic, .f20)], add: [entry(dnd, .f18), entry(mic, .f19)],
                                            entry: { $0.entry }, make: { .entry($0) })
        XCTAssertEqual(merged, [.opaque("x"), .entry(capsToEscape), .entry(entry(mic, .f19)), .entry(entry(dnd, .f18))],
                       "an entry already present is not added twice")
    }

    /// The review's case: the Mic → F18 workaround is in place and an
    /// ordinary slot holds F18 (a mouse button that sends F18). Nothing about
    /// that slot is a special key, so the mapping is never touched, and the
    /// slot keeps F18 when the workaround is gone again (no move to F20).
    func testAnF18ShortcutNextToTheWorkaroundStaysF18() {
        let workaround = entry(mic, .f18)
        let system = FakeKeyMapping([.entry(workaround)])
        let f18 = MappingFunctionKey.f18.carbonKeyCode
        let result = controller(system).apply(wanted: [], busyKeyCodes: [f18])
        XCTAssertEqual(result.keys, [:])
        XCTAssertEqual(result.problems, [:])
        XCTAssertEqual(system.writes, 0)
        XCTAssertEqual(system.items, [.entry(workaround)])

        system.items = []
        XCTAssertEqual(controller(system).apply(wanted: [], busyKeyCodes: [f18]), SpecialKeyMappingPlan())
        XCTAssertEqual(system.writes, 0, "no F-key is taken for a key nobody chose")
        XCTAssertEqual(record, [])
    }

    // MARK: - Wiring (source check: the app itself does not build on Linux)

    /// Review 1, finding 1: a key press while recording is recorded as the
    /// key pressed. An F13–F20 press can be a remapped special key, a real
    /// F-key or a mouse button, and the event does not say which, so the
    /// recorder must never turn it into a special key. The Special key picker
    /// (`chooseSpecialKey`) is the only way to choose one.
    /// Every plan the app makes passes the shortcuts' saved F-keys, so a
    /// restart maps each key to the F-key it had (and a preview agrees).
    func testTheAppPlansWithTheSavedFKeys() throws {
        let sources = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VoiceCore")
        let state = try String(contentsOf: sources.appendingPathComponent("VoiceAppState.swift"), encoding: .utf8)
        let calls = state.components(separatedBy: "specialKeyMapping?.preview(").count - 1
            + state.components(separatedBy: "specialKeyMapping.apply(").count - 1
        XCTAssertEqual(calls, 2, "one preview, one apply")
        XCTAssertEqual(state.components(separatedBy: "lastKeys: candidate.specialKeyLastKeys)").count - 1, 1)
        XCTAssertEqual(state.components(separatedBy: "lastKeys: macroBindings.specialKeyLastKeys)").count - 1, 1)
    }

    func testRecordingAKeyPressNeverRecordsASpecialKey() throws {
        let sources = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VoiceCore")
        func read(_ name: String) throws -> String {
            try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
        }
        func body(_ source: String, from start: String, to end: String) throws -> String {
            let from = try XCTUnwrap(source.range(of: start), start)
            let to = try XCTUnwrap(source.range(of: end, range: from.upperBound..<source.endIndex), end)
            return String(source[from.upperBound..<to.lowerBound])
        }
        let state = try read("VoiceAppState.swift")
        let capture = try body(state, from: "func beginMacroCapture(", to: "\n    }\n")
            .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        XCTAssertTrue(capture.contains("MacroBindings.keyPress(keyCode: UInt32(event.keyCode)"),
                      "the press goes through the pure rule, as pressed")
        for word in ["special", "Special", "macroShortcutRefusal", "readServices"] {
            XCTAssertFalse(capture.contains(word), "recording must not consult special keys or the key mapping: \(word)")
        }
        let choose = try body(state, from: "func chooseSpecialKey(", to: "\n    }\n")
        XCTAssertEqual(state.components(separatedBy: ".special(").count - 1, 1, "one place makes a special key")
        XCTAssertTrue(choose.contains("HotkeyConfig.special(key)"), "and it is the picker")

        let macros = try read("Macros.swift")
        let rule = try body(macros, from: "static func keyPress(", to: "\n    }\n")
        XCTAssertFalse(rule.contains("special"), "the pure rule records the key code and modifiers only")

        let names = try FileManager.default.contentsOfDirectory(atPath: sources.path).filter { $0.hasSuffix(".swift") }
        for name in names {
            XCTAssertFalse(try read(name).contains("specialKey(sending"),
                           "\(name): no lookup from a pressed F-key back to a special key")
        }
    }

    /// The mapping is applied only by the running app: started once at launch
    /// and removed at quit by the app delegate, never by `VoiceAppState`
    /// itself (tests, scenarios and RenderCheck build one).
    func testOnlyTheAppDelegateStartsAndStopsTheMapping() throws {
        let sources = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VoiceCore")
        func read(_ name: String) throws -> String {
            try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
        }
        func body(_ source: String, from start: String, to end: String) throws -> String {
            let from = try XCTUnwrap(source.range(of: start), start)
            let to = try XCTUnwrap(source.range(of: end, range: from.upperBound..<source.endIndex), end)
            return String(source[from.upperBound..<to.lowerBound])
        }
        let delegate = try read("VoiceAppDelegate.swift")
        let launch = try body(delegate, from: "func applicationDidFinishLaunching(", to: "\n    }\n")
        XCTAssertEqual(launch.components(separatedBy: "appState.startSpecialKeyMapping(HIDUserKeyMapping())").count, 2)
        let quit = try body(delegate, from: "func applicationWillTerminate(", to: "\n    }\n")
        XCTAssertTrue(quit.contains("appState?.stopSpecialKeyMapping()"))

        let names = try FileManager.default.contentsOfDirectory(atPath: sources.path).filter { $0.hasSuffix(".swift") }
        for name in names where name != "VoiceAppDelegate.swift" && name != "HIDUserKeyMapping.swift" {
            XCTAssertFalse(try read(name).contains("HIDUserKeyMapping("), "\(name) must not touch the key mapping")
        }
        let state = try read("VoiceAppState.swift")
        let start = try body(state, from: "func startSpecialKeyMapping(", to: "\n    }\n")
        XCTAssertTrue(start.contains("guard specialKeyMapping == nil"), "started once")
        let quitState = try body(state, from: "func stopSpecialKeyMapping(", to: "\n    }\n")
        XCTAssertTrue(quitState.contains("removeAll()"))
        let set = try body(state, from: "func setMacroShortcut(", to: "\n    }\n")
        XCTAssertTrue(set.contains("applySpecialKeyMappings()"), "clearing or changing a slot re-plans the mapping")
        XCTAssertTrue(set.contains("macroBindings = previous"), "a key whose mapping did not land keeps the old binding")
        XCTAssertTrue(start.contains("watchServices"), "a keyboard plugged in later gets the entries")

        // #19: a slot change plans with the bindings before it, so a key it
        // took out whose mapping a keyboard kept is reported on that slot,
        // in Settings (the action's note) and the CLI (the slot's warning).
        XCTAssertTrue(set.contains("applySpecialKeyMappings(before: previous)"))
        let apply = try body(state, from: "private func applySpecialKeyMappings(", to: "\n    }\n")
        XCTAssertTrue(apply.contains("specialKeysLeftMapped = macroBindings.specialKeysLeftMapped(specialKeysLeftMapped, before: before ?? macroBindings,"))
        XCTAssertTrue(apply.contains("stillMapped: plan.stillMapped"))
        let note = try body(try read("SettingsSection.swift"), from: "private func macroNoteDetail(", to: "\n    }\n")
        XCTAssertTrue(note.contains("appState.specialKeysLeftMapped[$0]?.action == action"))
        XCTAssertTrue(note.contains("SpecialKeyMessage.stillMapped(shown: key.titleKey).localized, isWarning: true"))
        let registry = try body(try read("SettingsRegistry.swift"), from: "private static func shortcut(", to: "\n    }\n")
        XCTAssertTrue(registry.contains("\"warning\": .optional(leftMapped.map { SpecialKeyMessage.stillMapped(shown: $0.titleKey).english })"))

        // Review 2: only per-keyboard writes. A write on the event system
        // client replaces every keyboard's own list.
        let hid = try read("HIDUserKeyMapping.swift")
        XCTAssertFalse(hid.contains("IOHIDEventSystemClientSetProperty"), "never the whole Mac's mapping")
        XCTAssertTrue(hid.contains("IOHIDServiceClientSetProperty"))
    }

    // MARK: - Messages

    func testMessagesNameTheKeyNotTheFKeyBehindIt() {
        XCTAssertEqual(SpecialKeyMessage.alsoUsed("Mic key", by: "Stop speech").english, "Mic key is also used by Stop speech.")
        XCTAssertEqual(SpecialKeyMessage.problem(.noFreeKey, shown: "Mic key", usedBy: nil).english,
                       "No free F13–F20 key is left for Mic key. Clear a shortcut or key mapping that uses one.")
        XCTAssertEqual(SpecialKeyMessage.problem(.sendsKeyInUse(.f18), shown: "Mic key", usedBy: "Start/stop dictation").english,
                       "Mic key already sends F18 on this Mac, and Start/stop dictation uses that key.")
        XCTAssertEqual(SpecialKeyMessage.problem(.sendsSharedKey(.f18), shown: "Mic key", usedBy: nil).english,
                       "Mic key already sends F18 on this Mac, and another key mapping sends that key too.")
        XCTAssertEqual(SpecialKeyMessage.stillMapped(shown: "Mic key").english,
                       "Mic key did not get its macOS function back on every keyboard: a keyboard kept Voice Hub's key mapping. Voice Hub tries again when a shortcut or keyboard changes, or when it opens.")
        for problem in [SpecialKeyProblem.noFreeKey, .remappedElsewhere, .sendsKeyInUse(.f13), .sendsSharedKey(.f13), .unavailable] {
            let message = SpecialKeyMessage.problem(problem, shown: "Spotlight key", usedBy: "Stop speech").english
            XCTAssertTrue(message.contains("Spotlight key"), message)
            XCTAssertTrue(message.hasSuffix("."), message)
        }
    }

    /// Every new string has an English and a French entry with the same
    /// placeholders (LocalizationTests checks the whole file on the Mac).
    func testNewStringsAreLocalized() throws {
        let root = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func strings(_ locale: String) throws -> [String: String] {
            let url = root.appendingPathComponent("Localizations/\(locale).lproj/Localizable.strings")
            return try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String], url.path)
        }
        let en = try strings("en")
        let fr = try strings("fr")
        var keys = SpecialKey.allCases.flatMap { [$0.titleKey, $0.lostFunctionKey] }
        keys += [SpecialKeyProblem.noFreeKey, .remappedElsewhere, .sendsKeyInUse(.f13), .sendsSharedKey(.f13), .unavailable].map {
            SpecialKeyMessage.problem($0, shown: "", usedBy: "").format
        }
        keys.append(SpecialKeyMessage.alsoUsed("", by: "").format)
        keys.append(SpecialKeyMessage.stillMapped(shown: "").format)
        keys += ["Special key", "Choose a key",
                 "For the Mic, Do Not Disturb or Spotlight key, click a slot, then choose the key under Special key. While such a key is assigned, its macOS function does not work. It works again when you clear the shortcut or quit Voice Hub."]
        for key in keys {
            XCTAssertEqual(en[key], key, "English entry for \(key)")
            let french = try XCTUnwrap(fr[key], "French entry for \(key)")
            XCTAssertNotEqual(french, key, "\(key) looks untranslated")
            XCTAssertEqual(french.components(separatedBy: "%@").count, key.components(separatedBy: "%@").count, key)
        }
    }
}

/// The first keyboard's part of a plan, for the single-keyboard tests.
private extension SpecialKeyMappingPlan {
    var add: [KeyMappingEntry] { changes[0x1000_0001]?.add ?? [] }
    var remove: [KeyMappingEntry] { changes[0x1000_0001]?.remove ?? [] }
}
