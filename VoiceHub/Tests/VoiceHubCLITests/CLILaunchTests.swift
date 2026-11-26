import Foundation
import XCTest
@testable import VoiceHubCLI
import VoiceHubControl

/// `app launch`/`app quit` and the enclosing-app lookup, with fakes: nothing
/// is launched and nothing sleeps.
final class CLILaunchTests: XCTestCase {
    private let appPath = "/tmp/vh-test/Voice Hub.app"

    func testEnclosingAppPath() {
        XCTAssertEqual(EnclosingApp.appPath(containing: "/tmp/vh-test/Voice Hub.app/Contents/MacOS/voice-hub"), appPath)
        XCTAssertNil(EnclosingApp.appPath(containing: "/opt/vh-test/bin/voice-hub"))
        XCTAssertNil(EnclosingApp.appPath(containing: "/tmp/vh-test/Voice Hub/Contents/MacOS/voice-hub"))
        XCTAssertNil(EnclosingApp.appPath(containing: "voice-hub"))
    }

    func testVersionComesFromTheEnclosingApp() {
        let cli = CLIHarness()
        XCTAssertEqual(cli.run(["--version"]).out, "voice-hub development build\n")
        cli.system.executablePath = appPath + "/Contents/MacOS/voice-hub"
        cli.system.files[appPath + "/Contents/Info.plist"] = plist(["CFBundleIdentifier": "com.driptothebone.voicehub",
                                                                   "CFBundleShortVersionString": "1.6.43"])
        XCTAssertEqual(cli.run(["--version"]).out, "voice-hub 1.6.43\n")
        XCTAssertEqual(cli.run(["--json", "--version"]).out, #"{"development_build":false,"ok":true,"version":"1.6.43"}"# + "\n")
    }

    func testLaunchTargetPrecedence() {
        let enclosing = EnclosingApp(path: appPath, bundleIdentifier: "com.driptothebone.voicehub", version: "1.6.43")
        XCTAssertEqual(AppLauncher.target(environment: ["VOICEHUB_APP_PATH": "/tmp/vh-test/Other.app"], enclosing: enclosing),
                       .path("/tmp/vh-test/Other.app"))
        XCTAssertEqual(AppLauncher.target(environment: [:], enclosing: enclosing), .path(appPath))
        XCTAssertEqual(AppLauncher.target(environment: ["VOICEHUB_APP_PATH": ""], enclosing: nil),
                       .bundleIdentifier("com.driptothebone.voicehub"))
    }

    func testOpenPassesVoiceHubVariablesButNeverClientKeys() {
        let environment = ["VOICEHUB_SERVER_PORT": "18788", "VOICEHUB_APP_SUPPORT_DIR": "/tmp/vh-test/support",
                           "VOICEHUB_API_KEY": "dummy-key", "VOICEHUB_TOKEN": "dummy-token", "VOICEHUB_SERVER_TOKEN": "dummy-dev",
                           "HOME": "/tmp/vh-test-home",
                           "PATH": "/usr/bin"]
        XCTAssertEqual(AppLauncher.openArguments(target: .path(appPath), environment: environment),
                       ["-g", "--env", "VOICEHUB_APP_SUPPORT_DIR=/tmp/vh-test/support",
                        "--env", "VOICEHUB_SERVER_PORT=18788", "-a", appPath])
        XCTAssertEqual(AppLauncher.openArguments(target: .bundleIdentifier("com.driptothebone.voicehub"), environment: [:]),
                       ["-g", "-b", "com.driptothebone.voicehub"])
    }

    func testLaunchOpensTheAppAndWaitsForItToAnswer() {
        let cli = CLIHarness()
        cli.environment["VOICEHUB_SERVER_PORT"] = "18788"
        cli.system.executablePath = appPath + "/Contents/MacOS/voice-hub"
        cli.system.files[appPath + "/Contents/Info.plist"] = plist(["CFBundleIdentifier": "com.driptothebone.voicehub"])
        cli.control.running = false
        cli.control.replies["app.info"] = Fixtures.appInfo
        cli.system.onRun = { _, _ in
            // The app answers after two polls.
            var sleeps = 0
            cli.system.onSleep = { sleeps += 1; if sleeps == 2 { cli.control.running = true } }
        }
        let run = cli.run(["app", "launch"])
        XCTAssertEqual(run.code, 0, run.err)
        XCTAssertEqual(run.out, "Voice Hub started (1.6.43).\n")
        XCTAssertEqual(run.err, "Starting Voice Hub…\n")
        XCTAssertEqual(cli.system.runs.count, 1)
        XCTAssertEqual(cli.system.runs[0].0, "/usr/bin/open")
        XCTAssertEqual(cli.system.runs[0].1, ["-g", "--env", "VOICEHUB_BACKGROUND_LAUNCH=1",
                                              "--env", "VOICEHUB_CONTROL_SOCKET=/tmp/vh-test/control.sock",
                                              "--env", "VOICEHUB_SERVER_PORT=18788", "-a", appPath])
        XCTAssertEqual(cli.system.sleeps, [0.5, 0.5])
        XCTAssertEqual(cli.control.commands, ["app.info", "app.info", "app.info", "app.info"])

        let json = CLIHarness()
        json.control.replies["app.info"] = Fixtures.appInfo
        XCTAssertTrue(json.run(["--json", "app", "launch"]).out.contains(#""launched":false"#))
    }

    func testOpenRevealsRunningAppAndLaunchesStoppedApp() {
        let cli = CLIHarness()
        cli.control.replies["app.info"] = Fixtures.appInfo
        cli.control.replies["app.open"] = ["opened": true]
        let running = cli.run(["--json", "app", "open"])
        XCTAssertEqual(running.code, 0, running.err)
        XCTAssertEqual(running.out, #"{"ok":true,"opened":true}"# + "\n")
        XCTAssertEqual(cli.control.commands, ["app.info", "app.open"])
        XCTAssertTrue(cli.system.runs.isEmpty)

        let stopped = CLIHarness()
        stopped.control.running = false
        stopped.control.replies = ["app.info": Fixtures.appInfo, "app.open": ["opened": true]]
        stopped.system.onRun = { _, _ in stopped.control.running = true }
        let opened = stopped.run(["app", "open"])
        XCTAssertEqual(opened.code, 0, opened.err)
        XCTAssertEqual(opened.out, "Voice Hub window opened.\n")
        XCTAssertEqual(stopped.system.runs.count, 1)
        XCTAssertEqual(stopped.control.commands.last, "app.open")

        let remote = CLIHarness().run(["--host", "other.example", "app", "open"])
        XCTAssertEqual(remote.code, 2)
    }

    func testLaunchTimesOutAfterTwentySeconds() {
        let cli = CLIHarness()
        cli.environment["VOICEHUB_APP_PATH"] = appPath
        cli.system.directories.insert(appPath)
        cli.control.running = false
        let run = cli.run(["app", "launch"])
        XCTAssertEqual(run.code, 3)
        XCTAssertTrue(run.err.contains("Voice Hub did not answer within 20 seconds of being opened."))
        XCTAssertTrue(run.err.contains("Open Anyway"))
        XCTAssertEqual(cli.system.sleeps.reduce(0, +), 20, accuracy: 0.01)
    }

    func testLaunchFailures() {
        let missing = CLIHarness()
        missing.environment["VOICEHUB_APP_PATH"] = "/tmp/vh-test/Nowhere.app"
        missing.control.running = false
        let noApp = missing.run(["app", "launch"])
        XCTAssertEqual(noApp.code, 2)
        XCTAssertEqual(noApp.err, "voice-hub: There is no app at /tmp/vh-test/Nowhere.app.\nHint: Set VOICEHUB_APP_PATH to the location of Voice Hub.app.\n")
        XCTAssertTrue(missing.system.runs.isEmpty)

        let refused = CLIHarness()
        refused.environment["VOICEHUB_APP_PATH"] = appPath
        refused.system.directories.insert(appPath)
        refused.control.running = false
        refused.system.runStatus = 1
        let failed = refused.run(["app", "launch"])
        XCTAssertEqual(failed.code, 1)
        XCTAssertTrue(failed.err.contains("open exited with status 1"))

        let forbidden = CLIHarness()
        forbidden.control.errors["app.info"] = ControlError(.forbidden, "Another user owns this control channel.")
        XCTAssertEqual(forbidden.run(["app", "launch"]).code, 4)
        XCTAssertTrue(forbidden.system.runs.isEmpty)
    }

    func testQuitWaitsForTheSocketToGoAway() {
        let socket = "/tmp/vh-test/control.sock"
        let cli = CLIHarness()
        cli.system.files[socket] = Data()
        cli.control.replies["app.quit"] = ["quitting": true]
        var sleeps = 0
        cli.system.onSleep = { sleeps += 1; if sleeps == 3 { cli.system.files[socket] = nil } }
        let run = cli.run(["app", "quit"])
        XCTAssertEqual(run.code, 0, run.err)
        XCTAssertEqual(run.out, "Voice Hub quit.\n")
        XCTAssertEqual(cli.system.sleeps, [0.25, 0.25, 0.25])

        let notRunning = CLIHarness()
        notRunning.control.running = false
        let idle = notRunning.run(["--json", "app", "quit"])
        XCTAssertEqual(idle.code, 0)
        XCTAssertEqual(idle.out, #"{"ok":true,"running":false,"was_running":false}"# + "\n")

        let stuck = CLIHarness()
        stuck.system.files[socket] = Data()
        stuck.control.replies = ["app.quit": ["quitting": true], "app.info": Fixtures.appInfo]
        let still = stuck.run(["app", "quit"])
        XCTAssertEqual(still.code, 1)
        XCTAssertTrue(still.err.contains("still running 10 seconds"))
        XCTAssertEqual(stuck.system.sleeps.reduce(0, +), 10, accuracy: 0.01)

        // A recording started just before the quit landed, so the app stayed:
        // exit 8 with the stop/cancel hint, not "quit it from the menu bar".
        let raced = CLIHarness()
        raced.system.files[socket] = Data()
        var recording = Fixtures.status.objectValue!
        recording["dictation"] = ["state": "recording", "queued": 0, "held": 0, "failed": 0]
        raced.control.replies = ["app.quit": ["quitting": true], "app.info": Fixtures.appInfo, "status": .object(recording)]
        let busy = raced.run(["app", "quit"])
        XCTAssertEqual(busy.code, 8)
        XCTAssertEqual(busy.err, "voice-hub: A dictation started recording, so Voice Hub did not quit. Quitting now would lose it.\n"
                       + "Hint: Stop it first with voice-hub dictation stop (or discard it with voice-hub dictation cancel --yes), then quit.\n")
        XCTAssertEqual(raced.system.sleeps.reduce(0, +), 1, accuracy: 0.01, "noticed after a second, not ten")

        // A socket file left by a crashed app: nothing answers, so it is gone.
        let stale = CLIHarness()
        stale.system.files[socket] = Data()
        stale.control.replies["app.quit"] = ["quitting": true]
        stale.control.errors["app.info"] = ControlError.notRunning()
        XCTAssertEqual(stale.run(["app", "quit"]).code, 0)
    }
}
