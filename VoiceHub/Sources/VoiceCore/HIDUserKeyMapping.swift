import Foundation
import IOKit.hidsystem

/// The user key mapping of each keyboard-like HID service, the
/// `UserKeyMapping` property that `hidutil property --matching … --set`
/// changes (#6). Read and written per service, never on the event system
/// client: a client-wide write (`hidutil` without `--matching`) replaces
/// every service's list, and with it any remap made for one keyboard. No
/// helper tool, no permission prompt.
///
/// Thin on purpose: which entries to add or remove, and the merge that keeps
/// every other entry as it is, are `SpecialKeyMapper` (unit-tested on Linux).
/// This file is checked on a Mac.
final class HIDUserKeyMapping: UserKeyMappingSystem {
    private static let property = "UserKeyMapping" as CFString
    private static let srcKey = "HIDKeyboardModifierMappingSrc"
    private static let dstKey = "HIDKeyboardModifierMappingDst"
    /// Voice Hub's tag (`KeyMappingEntry.voiceHub`), true on every item it
    /// writes. macOS ignores it: the keyboard filter reads only Src and Dst
    /// from each item (IOHIDFamily, `IOHIDKeyboardFilter::createMapFromArrayOfPairs`).
    private static let tagKey = "VoiceHubSpecialKey"

    /// Usages of the services that may send a special key: keyboard, keypad,
    /// consumer control (Mic, Spotlight) and system control (Do Not Disturb).
    private static let keyUsages: Set<[Int]> = [[0x01, 0x06], [0x01, 0x07], [0x0C, 0x01], [0x01, 0x80]]

    private let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
    private var notifyPort: IONotificationPortRef?
    private var addedIterator: io_iterator_t = 0
    private var removedIterator: io_iterator_t = 0
    private var changed: (() -> Void)?
    private var pending: [DispatchWorkItem] = []

    let session: String = HIDUserKeyMapping.bootSession()

    deinit {
        if addedIterator != 0 { IOObjectRelease(addedIterator) }
        if removedIterator != 0 { IOObjectRelease(removedIterator) }
        if let notifyPort { IONotificationPortDestroy(notifyPort) }
    }

    func readServices() -> [KeyMappingServiceID: [KeyMappingEntry]]? {
        var out: [KeyMappingServiceID: [KeyMappingEntry]] = [:]
        for (id, service) in keyServices() {
            guard let items = Self.readItems(service) else { return nil }
            out[id] = items.compactMap(Self.entry)
        }
        return out
    }

    func write(service id: KeyMappingServiceID, remove: [KeyMappingEntry], add: [KeyMappingEntry]) -> Bool {
        guard let service = keyServices()[id], let items = Self.readItems(service) else { return false }
        let merged = SpecialKeyMapper.merge(items, remove: remove, add: add, entry: Self.entry, make: Self.item)
        return IOHIDServiceClientSetProperty(service, Self.property, merged as CFArray)
    }

    /// A new HID event service (a keyboard plugged in, or a Bluetooth one
    /// reconnecting) gets only the client-wide mapping, so Voice Hub's
    /// entries are put back. A service that goes away (a keyboard unplugged)
    /// may have been what kept a key off, so the mapping is planned again
    /// then too (#19). The event system lists or drops a service a moment
    /// after IOKit publishes or terminates it, hence the delays.
    func watchServices(_ changed: @escaping () -> Void) {
        guard notifyPort == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        notifyPort = port
        self.changed = changed
        IONotificationPortSetDispatchQueue(port, .main)
        let callback: IOServiceMatchingCallback = { context, iterator in
            guard let context else { return }
            let me = Unmanaged<HIDUserKeyMapping>.fromOpaque(context).takeUnretainedValue()
            if HIDUserKeyMapping.drain(iterator) { me.servicesChanged() }
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        // Each call takes its own matching dictionary (the call consumes it).
        let added = IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, IOServiceMatching("IOHIDEventService"),
                                                     callback, context, &addedIterator)
        if added == KERN_SUCCESS { _ = Self.drain(addedIterator) }   // arms the notification; these exist already
        let removed = IOServiceAddMatchingNotification(port, kIOTerminatedNotification, IOServiceMatching("IOHIDEventService"),
                                                       callback, context, &removedIterator)
        if removed == KERN_SUCCESS { _ = Self.drain(removedIterator) }   // arms the notification
    }

    private func servicesChanged() {
        pending.forEach { $0.cancel() }
        pending = [1.0, 4.0].map { delay in
            let work = DispatchWorkItem { [weak self] in self?.changed?() }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return work
        }
    }

    /// Release every service the iterator holds. True when there was one.
    private static func drain(_ iterator: io_iterator_t) -> Bool {
        var any = false
        while case let object = IOIteratorNext(iterator), object != 0 {
            any = true
            IOObjectRelease(object)
        }
        return any
    }

    /// The services that may send a special key, by registry ID.
    private func keyServices() -> [KeyMappingServiceID: IOHIDServiceClient] {
        guard let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] else { return [:] }
        var out: [KeyMappingServiceID: IOHIDServiceClient] = [:]
        for service in services {
            let pairs = IOHIDServiceClientCopyProperty(service, "DeviceUsagePairs" as CFString) as? [[String: Any]] ?? []
            let usages = pairs.compactMap { pair -> [Int]? in
                guard let page = pair["DeviceUsagePage"] as? Int, let usage = pair["DeviceUsage"] as? Int else { return nil }
                return [page, usage]
            }
            guard usages.contains(where: Self.keyUsages.contains),
                  let id = IOHIDServiceClientGetRegistryID(service) as? NSNumber else { continue }
            out[id.uint64Value] = service
        }
        return out
    }

    /// Every item of the service's mapping as it is (an empty list when there
    /// is none), or nil when the property is something other than a list.
    private static func readItems(_ service: IOHIDServiceClient) -> [Any]? {
        guard let value = IOHIDServiceClientCopyProperty(service, property) else { return [] }
        return value as? [Any]
    }

    /// An item that is exactly a source and a destination (someone else's),
    /// or exactly those and Voice Hub's tag set to true (Voice Hub's, if its
    /// record names it too). Anything else is unreadable here and is kept
    /// untouched.
    private static func entry(_ item: Any) -> KeyMappingEntry? {
        guard let dictionary = item as? [String: Any],
              let src = dictionary[srcKey] as? NSNumber, let dst = dictionary[dstKey] as? NSNumber else { return nil }
        switch dictionary.count {
        case 2:
            return KeyMappingEntry(src: src.uint64Value, dst: dst.uint64Value)
        case 3:
            guard let tag = dictionary[tagKey] as? NSNumber, CFGetTypeID(tag) == CFBooleanGetTypeID(),
                  tag.boolValue else { return nil }
            return .ours(src.uint64Value, dst.uint64Value)
        default:
            return nil
        }
    }

    /// Voice Hub writes only its own, tagged entries.
    private static func item(_ entry: KeyMappingEntry) -> Any {
        var item: [String: Any] = [srcKey: NSNumber(value: entry.src), dstKey: NSNumber(value: entry.dst)]
        if entry.voiceHub { item[tagKey] = kCFBooleanTrue }
        return item as NSDictionary
    }

    /// The boot session's UUID (`kern.bootsessionuuid`): new at every
    /// restart, when macOS clears the user key mappings.
    private static func bootSession() -> String {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return "unknown" }
        return String(cString: buffer)
    }
}
