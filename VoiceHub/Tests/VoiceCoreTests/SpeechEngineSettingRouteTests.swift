#if os(macOS)
import Foundation
import VoiceHubControl
import XCTest
@testable import VoiceCore

/// Review pass 4, finding 1 (#103): `settings set speech.engine servers`
/// in any spelling the registry accepts (`SPEECH.ENGINE`, ` speech.engine `,
/// `speech.engine`) goes through the real control handler and answers,
/// while the popover's real status model and a synchronous main-queue
/// preferences observer are live. Both make a preferences write wait for
/// the main queue; on 96d731b the upper-case and padded spellings took the
/// main-thread route, which waited for the speech-server owner, and
/// deadlocked.
///
/// Each case runs in a killable child process with its own HOME,
/// preferences and app data (`navigationFixtureConstruction`: no startup
/// work): a deadlock fails that case and never hangs the suite. The reply
/// itself must come within 5 seconds.
final class SpeechEngineSettingRouteTests: XCTestCase {
    func testAnUpperCaseKeyAnswersWithTheMainQueueObserved() throws {
        try settingTheEngineAnswers(key: "SPEECH.ENGINE")
    }

    func testAPaddedKeyAnswersWithTheMainQueueObserved() throws {
        try settingTheEngineAnswers(key: " speech.engine ")
    }

    func testTheLowerCaseKeyAnswersWithTheMainQueueObserved() throws {
        try settingTheEngineAnswers(key: "speech.engine")
    }

    private func settingTheEngineAnswers(key: String, test: String = #function) throws {
        try inIsolatedChild(test: test) {
            let env = ProcessInfo.processInfo.environment
            let root = try XCTUnwrap(env[Self.rootVariable])
            for path in [Paths.home, Paths.appSupportDir, Paths.modelsRoot, APIKeyStore.defaultURL.path] {
                guard FixturePathIsolation.isInside(path, root: root) else {
                    return XCTFail("\(path) is not isolated; no app state is constructed")
                }
            }
            let (defaults, suite) = ThrowawayDefaults.make("SpeechEngineSettingRouteTests")
            defer { ThrowawayDefaults.remove(suite) }
            let store = SpeechServerSettingsStore(defaults: defaults)
            try store.save(SpeechServerSettings(location: .thisMac, servers: [SpeechServer(id: "a1", host: "100.64.0.7")]))
            let savedStore = SettingsRegistry.serverStore
            SettingsRegistry.serverStore = { store }
            defer { SettingsRegistry.serverStore = savedStore }

            // The popover's status model, observing every preferences change on the main queue.
            let status = ServerSpeechStatusModel(
                isSelected: { store.load().location == .servers }, check: { nil },
                counts: { ServerRoutingCounts(since: Date()) }, servers: { store.load().servers },
                notifications: .default, settingsNotifications: .default)
            // And one more synchronous main-queue observer of preferences.
            var observed = 0
            let observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
                                                                  object: nil, queue: .main) { _ in
                _ = store.load()
                observed += 1
            }
            defer { NotificationCenter.default.removeObserver(observer) }

            VoiceAppState.navigationFixtureConstruction = true
            let state = VoiceAppState()
            VoiceAppState.navigationFixtureConstruction = false

            let recorder = ControlReplyRecorder()
            let request = ControlRequest(cmd: "settings.set", args: ["key": .string(key), "value": "servers"])
            AppControlRouter.dispatch(ControlIncoming(request: request, body: Data(), peerUID: getuid()),
                                      reply: recorder.replier(), appState: state)
            // The handler hops to the main queue, which is this thread: spin it.
            let deadline = Date().addingTimeInterval(5)
            while !recorder.closed && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            XCTAssertTrue(recorder.closed, "settings set \(key) servers answered within 5 seconds")
            let result = recorder.result
            XCTAssertEqual(result?.ok, true, "\(String(describing: result?.error))")
            XCTAssertEqual(result?.result?["setting"]?["key"], "speech.engine", "the registry's own key")
            XCTAssertEqual(result?.result?["setting"]?["value"], "servers")
            XCTAssertEqual(result?.result?["changed"], true)
            XCTAssertEqual(store.load().location, .servers)
            XCTAssertGreaterThan(observed, 0, "the main-queue observer saw the write")
            withExtendedLifetime((status, state)) {}
        }
    }

    // MARK: Child process

    private static let marker = "VOICEHUB_ENGINE_ROUTE_CHILD"
    private static let rootVariable = "VOICEHUB_ENGINE_ROUTE_ROOT"

    /// Runs `body` in a child `xctest` with its own HOME, preferences
    /// (`CFFIXED_USER_HOME`) and app data under a fresh folder; the parent
    /// kills it when it has not finished in `seconds`.
    private func inIsolatedChild(test: String, seconds: TimeInterval = 60, _ body: () throws -> Void) throws {
        let name = String(test.prefix { $0 != "(" })
        let parent = ProcessInfo.processInfo.environment
        if parent[Self.marker] == name { try body(); return }
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent("vh-engine-route-\(UUID().uuidString)")
        let folders = ["home", "support", "models", "data", "output"].map { root.appendingPathComponent($0) }
        for folder in folders { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        var environment = parent.filter { !$0.key.hasPrefix("VOICEHUB_") && $0.key != "GH_TOKEN" && $0.key != "GITHUB_TOKEN" }
        environment["HOME"] = folders[0].path
        environment["CFFIXED_USER_HOME"] = folders[0].path
        environment["VOICEHUB_APP_SUPPORT_DIR"] = folders[1].path
        environment["VOICEHUB_MODELS_ROOT"] = folders[2].path
        environment["VOICEHUB_HOME"] = folders[3].path
        environment["VOICEHUB_DIAGNOSTIC_LOG"] = folders[4].appendingPathComponent("diagnostic.log").path
        environment["VOICEHUB_PKILL"] = "/usr/bin/true"
        environment["VOICEHUB_RENDER_NO_LISTENER"] = "1"
        environment[Self.rootVariable] = root.path
        environment[Self.marker] = name
        environment["SDKROOT"] = "macosx"
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "\(String(reflecting: type(of: self)))/\(name)",
                           Bundle(for: type(of: self)).bundleURL.path]
        child.environment = environment
        try child.run()
        let deadline = Date().addingTimeInterval(seconds)
        while child.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if child.isRunning {
            kill(child.processIdentifier, SIGKILL)
            child.waitUntilExit()
            return XCTFail("settings set deadlocked (child killed after \(Int(seconds)) seconds): \(name)")
        }
        XCTAssertEqual(child.terminationStatus, 0, "the child failed: \(name)")
    }
}
#endif
