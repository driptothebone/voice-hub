import CoreAudio
import Foundation

/// The slow reads behind the Settings pane, kept off the main thread
/// (vh-perf, 2026-10-01).
///
/// Opening Settings used to walk the whole app-support folder synchronously
/// for the Storage row. Once a deploy backup lives there (thousands of files)
/// that walk took ~70 ms warm and up to ~1 s cold, inside the click. The pane
/// also asked CoreAudio for every device, twice per picker, on every redraw.
///
/// Now the folder size and the access-log count are read on a background
/// queue (the folder walk is also started when the popover appears, so the
/// value is usually ready before Settings opens), and the device lists are
/// read once per open and again only when the system's device list changes.
/// The model lives as long as the popover, so the last measured size is shown
/// at once on the next open while a fresh one is taken.
final class SettingsPaneModel: ObservableObject {
    /// nil until the first folder walk finishes.
    @Published private(set) var storageBytes: Int64?
    @Published private(set) var accessLogCount = 0
    @Published private(set) var inputDevices: [Services.AudioDeviceOption] = []
    @Published private(set) var outputDevices: [Services.AudioDeviceOption] = []

    private let storageRoot: URL
    private let accessLog: ServerAccessLog
    private let work = DispatchQueue(label: "voicehub.settings-pane", qos: .userInitiated)
    private var storageWalkRunning = false
    private var storageWalkPending = false
    private var accessLogTimer: Timer?
    private var deviceListener: AudioObjectPropertyListenerBlock?

    init(storageRoot: URL = URL(fileURLWithPath: Paths.appSupportDir),
         accessLog: ServerAccessLog = .shared) {
        self.storageRoot = storageRoot
        self.accessLog = accessLog
    }

    deinit {
        accessLogTimer?.invalidate()
        removeDeviceListener()
    }

    // MARK: - Lifecycle

    /// The popover (or Dock window) appeared: start measuring in the background.
    func prefetch() {
        refreshStorage()
    }

    /// Settings appeared.
    func open() {
        refreshDevices()
        installDeviceListener()
        refreshStorage()
        refreshAccessLogCount()
        accessLogTimer?.invalidate()
        accessLogTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.refreshAccessLogCount()
        }
    }

    /// Settings disappeared.
    func close() {
        accessLogTimer?.invalidate()
        accessLogTimer = nil
        removeDeviceListener()
    }

    // MARK: - Data

    /// Re-measure the folder off the main thread; overlapping requests coalesce.
    func refreshStorage() {
        guard !storageWalkRunning else { storageWalkPending = true; return }
        storageWalkRunning = true
        let root = storageRoot
        work.async { [weak self] in
            let bytes = AppStorageUsage.bytes(at: root)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if storageBytes != bytes { storageBytes = bytes }
                storageWalkRunning = false
                if storageWalkPending { storageWalkPending = false; refreshStorage() }
            }
        }
    }

    func refreshAccessLogCount() {
        let log = accessLog
        work.async { [weak self] in
            let count = log.count()
            DispatchQueue.main.async { [weak self] in
                guard let self, accessLogCount != count else { return }
                accessLogCount = count
            }
        }
    }

    private func refreshDevices() {
        // CoreAudio property reads can stall while a device is busy/reconfiguring.
        // Keep the previous list visible until the background read completes,
        // just as storage/access-log reads do. Publish only on the main queue.
        work.async { [weak self] in
            let inputs = Services.availableInputDevices()
            let outputs = Services.availableOutputDevices()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if inputDevices != inputs { inputDevices = inputs }
                if outputDevices != outputs { outputDevices = outputs }
            }
        }
    }

    private static var devicesAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    /// Plugging or unplugging a device updates the pickers while Settings shows.
    private func installDeviceListener() {
        guard deviceListener == nil else { return }
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refreshDevices() }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                               &Self.devicesAddress, .main, listener) == noErr {
            deviceListener = listener
        }
    }

    private func removeDeviceListener() {
        guard let listener = deviceListener else { return }
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                               &Self.devicesAddress, .main, listener)
        deviceListener = nil
    }
}
