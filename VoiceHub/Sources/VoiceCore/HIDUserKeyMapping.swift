import Foundation
import IOKit.hidsystem

/// The user key mapping, the `UserKeyMapping` property that
/// `hidutil property --set '{"UserKeyMapping":[…]}'` changes, read and
/// written on the HID event system client as `hidutil` does without
/// `--matching` (#6). No helper tool, no permission prompt.
///
/// Thin on purpose: which entries to add or remove, and the merge that keeps
/// every other entry as it is, are `SpecialKeyMapper` (unit-tested on Linux).
/// This file is checked on a Mac.
final class HIDUserKeyMapping: UserKeyMappingSystem {
    private static let property = "UserKeyMapping" as CFString
    private static let srcKey = "HIDKeyboardModifierMappingSrc"
    private static let dstKey = "HIDKeyboardModifierMappingDst"

    private let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)

    func readEntries() -> [KeyMappingEntry]? {
        readItems()?.compactMap(Self.entry)
    }

    func write(remove: [KeyMappingEntry], add: [KeyMappingEntry]) -> Bool {
        guard let items = readItems() else { return false }
        let merged = SpecialKeyMapper.merge(items, remove: remove, add: add, entry: Self.entry, make: Self.item)
        return IOHIDEventSystemClientSetProperty(client, Self.property, merged as CFArray)
    }

    /// Every item of the mapping as it is (an empty list when there is none),
    /// or nil when the property is something other than a list.
    private func readItems() -> [Any]? {
        guard let value = IOHIDEventSystemClientCopyProperty(client, Self.property) else { return [] }
        return value as? [Any]
    }

    /// An item that is exactly a source and a destination; anything else is
    /// unreadable here and is kept untouched.
    private static func entry(_ item: Any) -> KeyMappingEntry? {
        guard let dictionary = item as? [String: Any], dictionary.count == 2,
              let src = dictionary[srcKey] as? NSNumber, let dst = dictionary[dstKey] as? NSNumber else { return nil }
        return KeyMappingEntry(src: src.uint64Value, dst: dst.uint64Value)
    }

    private static func item(_ entry: KeyMappingEntry) -> Any {
        [srcKey: NSNumber(value: entry.src), dstKey: NSNumber(value: entry.dst)] as NSDictionary
    }
}
