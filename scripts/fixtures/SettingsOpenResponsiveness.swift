import Foundation
import Combine

// External I/O boundaries only. The runner appends the WHOLE, unchanged
// SettingsPaneModel.swift, not a replacement model/open implementation.
// No app delegate/state, hotkeys, models, microphone, network or credentials.
enum Paths { static var appSupportDir: String { CommandLine.arguments[1] } }
final class ServerAccessLog {
    static let shared = ServerAccessLog()
    func count() -> Int { 0 }
}
enum Services {
    struct AudioDeviceOption: Equatable { let id: String }
    private static let lock = NSLock()
    private static var reads = 0
    private static var mainReads = 0
    private static var completedReads = 0
    static var readCounts: (Int, Int, Int) {
        lock.lock(); defer { lock.unlock() }; return (reads, mainReads, completedReads)
    }
    private static func read(_ id: String) -> [AudioDeviceOption] {
        lock.lock()
        reads += 1
        if Thread.isMainThread { mainReads += 1 }
        lock.unlock()
        Thread.sleep(forTimeInterval: 0.15) // finite slow external enumeration
        lock.lock(); completedReads += 1; lock.unlock()
        return [.init(id: id)]
    }
    static func availableInputDevices() -> [AudioDeviceOption] { read("synthetic-input") }
    static func availableOutputDevices() -> [AudioDeviceOption] { read("synthetic-output") }
}

@main struct SettingsOpenResponsiveness {
    @MainActor static func main() throws {
        let model = SettingsPaneModel(storageRoot: URL(fileURLWithPath: Paths.appSupportDir), accessLog: ServerAccessLog())
        var rows: [[String: Any]] = []
        var publishedOffMain = false
        let inputSubscription = model.$inputDevices.dropFirst().sink { _ in
            if !Thread.isMainThread { publishedOffMain = true }
        }
        let outputSubscription = model.$outputDevices.dropFirst().sink { _ in
            if !Thread.isMainThread { publishedOffMain = true }
        }
        for name in ["first-open", "retained-reopen"] {
            let initialReads = Services.readCounts.2
            let previousInputs = model.inputDevices
            let previousOutputs = model.outputDevices
            let start = ProcessInfo.processInfo.systemUptime
            var callback: Double?
            DispatchQueue.main.async { callback = ProcessInfo.processInfo.systemUptime - start }
            model.open() // Actual production entry point, including listener lifecycle.
            let openSeconds = ProcessInfo.processInfo.systemUptime - start
            // A pending refresh must not empty either picker (or make Settings
            // interpret an empty list as a disconnected selected device).
            let retainedLists = model.inputDevices == previousInputs && model.outputDevices == previousOutputs
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                if callback != nil && Services.readCounts.2 >= initialReads + 2
                    && model.inputDevices.count == 1 && model.outputDevices.count == 1 { break }
            }
            let counts = Services.readCounts
            let valid = callback != nil && counts.2 >= initialReads + 2
                && model.inputDevices == [.init(id: "synthetic-input")]
                && model.outputDevices == [.init(id: "synthetic-output")]
                && !publishedOffMain
            rows.append(["case": name, "valid": valid, "open_seconds": openSeconds,
                         "main_callback_seconds": callback ?? -1,
                         "responsive": valid && retainedLists && counts.1 == 0 && openSeconds < 0.1 && (callback ?? 99) < 0.1,
                         "retained_picker_lists": retainedLists,
                         "main_thread_device_reads": counts.1])
            model.close()
        }
        withExtendedLifetime((inputSubscription, outputSubscription)) {}
        let valid = rows.allSatisfy { $0["valid"] as? Bool == true }
        let responsive = rows.allSatisfy { $0["responsive"] as? Bool == true }
        let report: [String: Any] = ["scope": "actual SettingsPaneModel.open with slow synthetic external device reads; not delegate/window or laptop incident",
                                     "valid": valid, "all_responsive": responsive, "rows": rows]
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted])
        try data.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
        print(String(decoding: data, as: UTF8.self))
        exit(!valid ? 2 : responsive ? 0 : 1)
    }
}
