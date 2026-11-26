import Foundation
import XCTest
@testable import VoiceHubCLI
import VoiceHubControl

/// Progress output, key expiry conversion and size formatting.
final class CLIProgressTests: XCTestCase {
    private func downloadEvents(_ percents: [Int], total: Int = 3_095_033_483) -> [ControlEvent] {
        percents.map { percent in
            // Rounded up, so 10% of the bytes reads as 10%, not 9.99%.
            ControlEvent(id: "r", event: "progress", data: ["model": "large-v3", "bytes": .int((total * percent + 99) / 100),
                                                            "total": .int(total)])
        }
    }

    func testHumanProgressPrintsAboutEveryTenPercentWhenNotATerminal() {
        let cli = CLIHarness()
        cli.control.events["models.install"] = downloadEvents([0, 5, 10, 15, 55, 100])
        cli.control.replies["models.install"] = ["model": "large-v3", "outcome": "downloaded"]
        let run = cli.run(["models", "download", "large-v3"])
        XCTAssertEqual(run.code, 0)
        XCTAssertEqual(run.out, "Downloaded and verified large-v3.\n")
        XCTAssertEqual(run.err, """
        Downloading large-v3: 0% (0 bytes of 3.1 GB)
        Downloading large-v3: 10% (310 MB of 3.1 GB)
        Downloading large-v3: 55% (1.7 GB of 3.1 GB)
        Downloading large-v3: 100% (3.1 GB of 3.1 GB)

        """)
    }

    func testHumanProgressUpdatesOneLineOnATerminal() {
        let cli = CLIHarness()
        cli.console.stderrIsTerminal = true
        cli.control.events["models.verify"] = downloadEvents([10, 20], total: 1_000)
        cli.control.replies["models.verify"] = ["model": "large-v3", "verified": true, "sha256": "ab12"]
        let run = cli.run(["models", "verify", "large-v3"])
        XCTAssertEqual(run.err, "\rChecking large-v3: 10% (100 bytes of 1.0 KB)\u{1B}[K\rChecking large-v3: 20% (200 bytes of 1.0 KB)\u{1B}[K\n")
        XCTAssertEqual(run.out, "large-v3 is intact (SHA-256 ab12).\n")

        // An error still ends the progress line first.
        let failing = CLIHarness()
        failing.console.stderrIsTerminal = true
        failing.control.handler = { _, _ in throw ControlError(.failed, "SHA-256 mismatch.", hint: "voice-hub models repair large-v3") }
        XCTAssertEqual(failing.run(["models", "verify", "large-v3"]).code, 1)
    }

    func testManyUpdatesAreThrottled() {
        // 1,000 updates of 1 KB each over 1 MB: one JSON line per whole percent.
        let total = 1_000_000
        let events = (1...1_000).map { step in
            ControlEvent(id: "r", event: "progress", data: ["model": "large-v3", "bytes": .int(step * 1_000), "total": .int(total)])
        }
        let json = CLIHarness()
        json.control.events["models.install"] = events
        json.control.replies["models.install"] = ["model": "large-v3", "outcome": "downloaded"]
        let lines = json.run(["--json", "models", "download", "large-v3"]).out.split(separator: "\n")
        XCTAssertEqual(lines.count, 102, "one line for each percent from 0 to 100, then the result")
        XCTAssertEqual(lines.first, #"{"bytes":1000,"event":"progress","model":"large-v3","total":1000000}"#)
        XCTAssertEqual(lines.last, #"{"model":"large-v3","ok":true,"outcome":"downloaded"}"#)

        let terminal = CLIHarness()
        terminal.console.stderrIsTerminal = true
        terminal.control.events["models.install"] = events
        terminal.control.replies["models.install"] = ["model": "large-v3", "outcome": "downloaded"]
        let err = terminal.run(["models", "download", "large-v3"]).err
        XCTAssertLessThanOrEqual(err.components(separatedBy: "\r").count - 1, 1_000)
        XCTAssertGreaterThanOrEqual(err.components(separatedBy: "\r").count - 1, 101)
        XCTAssertTrue(err.hasSuffix("\rDownloading large-v3: 100% (1.0 MB of 1.0 MB)\u{1B}[K\n"))
    }

    /// A repair (or a download over a file of the right size) first checks the
    /// existing file (phase "verify", 0 to 100%), then downloads it again from 0
    /// bytes (phase "download"). Without a terminal the download used to print
    /// nothing at all, because its 10% steps never went above the check's 100%.
    func testRepairPrintsTheCheckAndThenTheDownload() {
        let total = 1_000_000
        func events(_ phase: String, _ percents: [Int]) -> [ControlEvent] {
            percents.map { percent in
                ControlEvent(id: "r", event: "progress", data: ["model": "large-v3", "bytes": .int(total * percent / 100),
                                                                "total": .int(total), "phase": .string(phase)])
            }
        }
        let sequence = events("verify", [0, 50, 100]) + events("download", [0, 50, 100])
        let cli = CLIHarness()
        cli.control.events["models.install"] = sequence
        cli.control.replies["models.install"] = ["model": "large-v3", "outcome": "downloaded"]
        let run = cli.run(["models", "repair", "large-v3"])
        XCTAssertEqual(run.code, 0, run.err)
        XCTAssertEqual(run.out, "Repaired large-v3; it is downloaded and verified.\n")
        XCTAssertEqual(run.err, """
        Checking large-v3: 0% (0 bytes of 1.0 MB)
        Checking large-v3: 50% (500 KB of 1.0 MB)
        Checking large-v3: 100% (1.0 MB of 1.0 MB)
        Repairing large-v3: 0% (0 bytes of 1.0 MB)
        Repairing large-v3: 50% (500 KB of 1.0 MB)
        Repairing large-v3: 100% (1.0 MB of 1.0 MB)

        """)

        let json = CLIHarness()
        json.control.events["models.install"] = sequence
        json.control.replies["models.install"] = ["model": "large-v3", "outcome": "downloaded"]
        let lines = json.run(["--json", "models", "repair", "large-v3"]).out.split(separator: "\n")
        XCTAssertEqual(lines.count, 7, "0, 50 and 100% of each phase, then the result")
        XCTAssertEqual(lines[3], #"{"bytes":0,"event":"progress","model":"large-v3","phase":"download","total":1000000}"#)

        // A count that goes back without a phase (a restarted download) keeps printing too.
        let restart = CLIHarness()
        restart.control.events["models.install"] = downloadEvents([0, 60, 10, 60])
        restart.control.replies["models.install"] = ["model": "large-v3", "outcome": "downloaded"]
        XCTAssertEqual(restart.run(["models", "download", "large-v3"]).err.split(separator: "\n").count, 4)

        let checking: JSONValue = ["models": [Fixtures.model],
                                   "install": ["running": true, "model": "large-v3", "operation": "repair",
                                               "phase": "verify", "bytes": 500, "total": 1_000]]
        XCTAssertTrue(CLIRender.models(checking).hasSuffix("\nCheck in progress: large-v3 50% (500 bytes of 1.0 KB)"))
    }

    func testDictationWaitShowsProgressThenTheTranscript() {
        let cli = CLIHarness()
        cli.control.events["dictation.stop"] = [ControlEvent(id: "r", event: "state", data: ["job_id": "j1", "state": "queued"]),
                                                ControlEvent(id: "r", event: "state", data: ["job_id": "j1", "state": "transcribing"])]
        cli.control.replies["dictation.stop"] = ["job_id": "j1", "text": "Hello there", "delivery": "none"]
        let run = cli.run(["dictation", "stop", "--wait"])
        XCTAssertEqual(run.out, "Hello there\n")
        XCTAssertEqual(run.err, "Dictation queued…\nTranscribing…\n")
        XCTAssertEqual(cli.control.sent.first?.timeout, 3600)

        cli.control.events["dictation.stop"] = []
        cli.control.replies["dictation.stop"] = ["job_id": "j1", "text": "", "delivery": "no_speech"]
        let silent = cli.run(["dictation", "stop", "--wait"])
        XCTAssertEqual(silent.out, "")
        XCTAssertEqual(silent.err, "No speech was detected.\n")
    }

    func testKeyExpiryConversion() throws {
        let now = Date(timeIntervalSince1970: 1_791_050_400) // 2026-10-03T18:00:00Z
        let paris = TimeZone(identifier: "Europe/Paris")!
        XCTAssertEqual(try KeyExpiry.parse("2027-01-31").wireValue(now: now, timeZone: paris), "2027-01-31T22:59:59Z")
        XCTAssertEqual(try KeyExpiry.parse("2026-10-10").wireValue(now: now, timeZone: paris), "2026-10-10T21:59:59Z")
        XCTAssertEqual(try KeyExpiry.parse("2026-10-03").wireValue(now: now, timeZone: paris), "2026-10-03T21:59:59Z")
        XCTAssertEqual(try KeyExpiry.parse("2027-01-31").wireValue(now: now, timeZone: TimeZone(identifier: "UTC")!),
                       "2027-01-31T23:59:59Z")
        XCTAssertEqual(try KeyExpiry.parse("30d").wireValue(now: now, timeZone: paris), "2026-11-02T18:00:00Z")
        XCTAssertEqual(try KeyExpiry.parse("1d").wireValue(now: now.addingTimeInterval(0.75), timeZone: paris), "2026-10-04T18:00:00Z")
        XCTAssertEqual(try KeyExpiry.parse("Never").wireValue(now: now, timeZone: paris), .null)
        XCTAssertThrowsError(try KeyExpiry.parse("2026-10-02").wireValue(now: now, timeZone: paris)) { error in
            XCTAssertEqual((error as? ControlError)?.code, .invalidArgument)
        }
        for bad in ["", "tomorrow", "2026-13-01", "2026-02-29", "26-01-01", "2026-1-01", "-3d", "d", "1.5d"] {
            XCTAssertThrowsError(try KeyExpiry.parse(bad), bad)
        }
        XCTAssertEqual(try KeyExpiry.parse("2028-02-29"), .endOfDay(year: 2028, month: 2, day: 29))

        // Through the command: the past date never reaches the app.
        let cli = CLIHarness()
        let past = cli.run(["--yes", "keys", "create", "phone", "--expires", "2026-10-02"])
        XCTAssertEqual(past.code, 2)
        XCTAssertEqual(past.err, "voice-hub: The expiry date is in the past.\n")
        XCTAssertTrue(cli.control.sent.isEmpty)
        cli.control.replies["keys.create"] = ["key": Fixtures.keyInfo, "secret": "vhk_3f9a1c2e_exampleSecretNotRealExampleSecretNotRea"]
        XCTAssertEqual(cli.run(["--yes", "keys", "create", "phone"]).code, 0)
        XCTAssertEqual(cli.control.args(0), #"{"confirm":true,"expires_at":null,"name":"phone","scopes":["stt","tts"]}"#)
    }

    func testByteFormat() {
        XCTAssertEqual(ByteFormat.string(0), "0 bytes")
        XCTAssertEqual(ByteFormat.string(1), "1 byte")
        XCTAssertEqual(ByteFormat.string(999), "999 bytes")
        XCTAssertEqual(ByteFormat.string(1_000), "1.0 KB")
        XCTAssertEqual(ByteFormat.string(999_960), "1.0 MB")
        XCTAssertEqual(ByteFormat.string(12_345_678), "12 MB")
        XCTAssertEqual(ByteFormat.string(312_000_000), "312 MB")
        XCTAssertEqual(ByteFormat.string(1_624_555_275), "1.6 GB")
        XCTAssertEqual(ByteFormat.string(3_095_033_483), "3.1 GB")
    }
}
