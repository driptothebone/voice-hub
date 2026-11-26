import Foundation
import XCTest
@testable import VoiceHubCLI
import VoiceHubControl

final class CLIParserTests: XCTestCase {
    private func command(_ arguments: [String], _ environment: [String: String] = [:],
                         file: StaticString = #filePath, line: UInt = #line) -> CLICommand? {
        do { return try CLIParser.parse(arguments, environment: environment).command }
        catch { XCTFail("\(arguments) failed: \(error)", file: file, line: line); return nil }
    }

    private func assertUsage(_ arguments: [String], _ code: ControlErrorCode = .badRequest,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try CLIParser.parse(arguments, environment: [:]), "\(arguments)", file: file, line: line) { error in
            let failure = error as? ControlError
            XCTAssertEqual(failure?.code, code, "\(arguments): \(String(describing: failure))", file: file, line: line)
            XCTAssertEqual(failure?.code.exitCode, .usage, file: file, line: line)
        }
    }

    func testAutomaticTranscriptionLanguage() {
        XCTAssertEqual(command(["transcribe", "a.wav", "--language", "AUTO"]),
                       .transcribe(file: "a.wav", language: "auto", model: nil))
    }

    func testEveryCommandParses() {
        let cases: [([String], CLICommand)] = [
            (["status"], .status),
            (["voices"], .voices(engine: nil)),
            (["voices", "--engine", "Piper"], .voices(engine: "piper")),
            (["languages"], .languages),
            (["storage"], .storage),
            (["update", "check"], .updateCheck(open: false)),
            (["update", "check", "--open"], .updateCheck(open: true)),
            (["cli", "status"], .cliStatus), (["cli", "install"], .cliInstall), (["cli", "remove"], .cliRemove),
            (["app", "relaunch"], .appRelaunch),
            (["speak", "--selection"], .speakSelection),
            (["pair", "laptop"], .pair(client: "laptop", toFile: nil)),
            (["pair", "laptop", "--to-file", "p.txt"], .pair(client: "laptop", toFile: "p.txt")),
            (["pair", "--cancel"], .pairCancel),
            (["keys", "create", "phone", "--to-file", "k.txt"], .keysCreate(name: "phone", scopes: ["stt", "tts"], expires: .never, toFile: "k.txt")),
            (["transcribe", "a.wav"], .transcribe(file: "a.wav", language: nil, model: nil)),
            (["transcribe", "a.wav", "--language", "FR", "--model", "large-v3-turbo"],
             .transcribe(file: "a.wav", language: "fr", model: "large-v3-turbo")),
            (["transcribe", "--job", "521E008E-5E11-4B62-BCCA-9ADAEFC56460"],
             .transcribeJob("521E008E-5E11-4B62-BCCA-9ADAEFC56460")),
            (["speak", "Hello"], .speak(text: "Hello", voice: nil, out: nil, play: false)),
            (["speak", "Hello", "there", "--voice", "River", "--out", "x.WAV"],
             .speak(text: "Hello there", voice: "River", out: "x.WAV", play: false)),
            (["speak", "Bonjour", "--play"], .speak(text: "Bonjour", voice: nil, out: nil, play: true)),
            (["speak", "--", "-5 degrees"], .speak(text: "-5 degrees", voice: nil, out: nil, play: false)),
            (["playback", "pause"], .playbackPause),
            (["playback", "stop"], .playbackStop),
            (["dictation", "start"], .dictationStart),
            (["dictation", "stop"], .dictationStop(insert: false, wait: false)),
            (["dictation", "stop", "--insert", "--wait"], .dictationStop(insert: true, wait: true)),
            (["dictation", "toggle"], .dictationToggle),
            (["dictation", "cancel"], .dictationCancel),
            (["dictation", "insert-last"], .dictationInsertLast),
            (["history", "list"], .historyList(limit: nil, full: false)),
            (["history", "list", "--limit", "5", "--full"], .historyList(limit: 5, full: true)),
            (["history", "show", "2"], .historyShow(.index(2))),
            (["history", "show", "6F1C2A4E"], .historyShow(.id("6F1C2A4E"))),
            (["history", "copy"], .historyCopyLast),
            (["history", "copy", "3"], .historyCopy(index: 3)),
            (["history", "copy-last"], .historyCopyLast),
            (["history", "clear"], .historyClear),
            (["jobs", "list"], .jobsList),
            (["jobs", "retry", "j1"], .jobsRetry("j1")),
            (["jobs", "discard", "j1"], .jobsDiscard("j1")),
            (["jobs", "insert", "j1"], .jobsInsert("j1")),
            (["models", "list"], .modelsList),
            (["models", "download", "large-v3"], .modelsInstall("large-v3", repair: false)),
            (["models", "repair", "large-v3"], .modelsInstall("large-v3", repair: true)),
            (["models", "verify", "large-v3"], .modelsVerify("large-v3")),
            (["models", "remove", "large-v3-turbo"], .modelsRemove("large-v3-turbo")),
            (["models", "enable", "Piper"], .modelsEnable("piper", enabled: true)),
            (["models", "disable", "whisper"], .modelsEnable("whisper", enabled: false)),
            (["settings", "list"], .settingsList),
            (["settings", "get", "tts.voice"], .settingsGet("tts.voice")),
            (["settings", "set", "tts.speed", "1.2"], .settingsSet("tts.speed", "1.2")),
            (["audio", "devices"], .audioDevices),
            (["network", "status"], .networkStatus),
            (["network", "api", "on"], .networkSet(key: "network.api", value: "on")),
            (["network", "lan", "yes"], .networkSet(key: "network.lan", value: "on")),
            (["network", "tailscale", "OFF"], .networkSet(key: "network.tailscale", value: "off")),
            (["network", "port", "8790"], .networkSet(key: "network.port", value: "8790")),
            (["network", "require-key", "false"], .networkSet(key: "network.require_key_local", value: "off")),
            (["network", "access-log"], .networkAccessLog(limit: nil)),
            (["network", "access-log", "--limit", "10"], .networkAccessLog(limit: 10)),
            (["keys", "list"], .keysList),
            (["keys", "create", "phone"], .keysCreate(name: "phone", scopes: ["stt", "tts"], expires: .never, toFile: nil)),
            (["keys", "create", "desk-pi", "--scope", "stt", "--expires", "30d"],
             .keysCreate(name: "desk-pi", scopes: ["stt"], expires: .days(30), toFile: nil)),
            (["keys", "create", "x", "--scope", "tts,stt,tts", "--expires", "2027-01-31"],
             .keysCreate(name: "x", scopes: ["stt", "tts"], expires: .endOfDay(year: 2027, month: 1, day: 31), toFile: nil)),
            (["keys", "revoke", "desk-pi"], .keysRevoke("desk-pi")),
            (["keys", "rename", "desk-pi", "kitchen-pi"], .keysRename("desk-pi", to: "kitchen-pi")),
            (["app", "launch"], .appLaunch),
            (["app", "quit"], .appQuit),
            (["app", "info"], .appInfo),
            (["doctor"], .doctor(deep: false)),
            (["doctor", "--deep"], .doctor(deep: true)),
            ([], .help([])),
            (["help"], .help([])),
            (["help", "models"], .help(["models"])),
            (["help", "keys", "create"], .help(["keys", "create"])),
            (["models", "download", "x", "--help"], .help(["models", "download"])),
            (["status", "-h"], .help(["status"])),
            (["--version"], .version),
        ]
        for (arguments, expected) in cases {
            XCTAssertEqual(command(arguments), expected, "\(arguments)")
        }
    }

    func testEveryCommandHasHelp() throws {
        for spec in CLISpecs.commands {
            let help = CLISpecs.help(spec.path)
            XCTAssertTrue(help.hasPrefix("Usage: voice-hub \(spec.name)"), spec.name)
            XCTAssertTrue(help.contains("Examples:"), spec.name)
            XCTAssertEqual(help.contains("\nArguments:\n"), !spec.arguments.isEmpty, "\(spec.name) describes its arguments")
            XCTAssertEqual(help.contains("\nOptions:\n"), !spec.options.isEmpty, spec.name)
            XCTAssertEqual(command(spec.path + ["--help"]), .help(spec.path))
        }
        for group in CLISpecs.groups {
            XCTAssertEqual(command([group.name, "--help"]), .help([group.name]))
            for sub in group.subcommands { XCTAssertNotNil(CLISpecs.command([group.name, sub]), "\(group.name) \(sub)") }
            XCTAssertTrue(CLISpecs.help([group.name]).contains("Commands:"))
        }
        XCTAssertTrue(CLISpecs.topLevel.contains("Exit codes:"))
        for code in CLIExitCode.allCases { XCTAssertTrue(CLISpecs.topLevel.contains("  \(code.rawValue)  "), "\(code)") }
    }

    func testInvalidCommandsAreUsageErrors() {
        assertUsage(["frobnicate"], .unknownCommand)
        assertUsage(["models", "frob"], .unknownCommand)
        assertUsage(["help", "frob"], .unknownCommand)
        assertUsage(["models"])
        assertUsage(["status", "extra"])
        assertUsage(["status", "--voice", "x"])
        assertUsage(["status", "--bogus"])
        assertUsage(["voices", "--engine", "espeak"], .invalidArgument)
        assertUsage(["transcribe"])
        assertUsage(["transcribe", "a.wav", "--language", "de"], .invalidArgument)
        assertUsage(["transcribe", "a.wav", "--voice", "River"])
        assertUsage(["transcribe", "a.wav", "b.wav"])
        assertUsage(["transcribe", "a.wav", "--job", "J1"])
        assertUsage(["transcribe", "--job", "J1", "--model", "large-v3"])
        assertUsage(["transcribe", "--job"])
        assertUsage(["status", "--job", "J1"])
        // The id goes into the /jobs/<id> path: never another route or a query.
        assertUsage(["transcribe", "--job", "J1/result"], .invalidArgument)
        assertUsage(["transcribe", "--job", "../health"], .invalidArgument)
        assertUsage(["transcribe", "--job", "J1?state=done"], .invalidArgument)
        assertUsage(["transcribe", "--job", ""])
        assertUsage(["transcribe", "--job", String(repeating: "A", count: 65)], .invalidArgument)
        assertUsage(["speak"])
        assertUsage(["speak", "   "], .invalidArgument)
        assertUsage(["speak", "hi", "--out", "x.mp3"], .invalidArgument)
        assertUsage(["speak", "hi", "--out", "x.wav", "--play"])
        assertUsage(["speak", "hi", "--voice"])
        assertUsage(["speak", "hi", "--selection"])
        assertUsage(["speak", "--selection", "--voice", "River"])
        assertUsage(["pair"])
        assertUsage(["pair", "laptop", "--cancel"])
        assertUsage(["pair", "--cancel", "--to-file", "p.txt"])
        assertUsage(["pair", "laptop", "--to-file", "-"], .invalidArgument)
        assertUsage(["keys", "create", "x", "--to-file", "-"], .invalidArgument)
        assertUsage(["keys", "list", "--to-file", "k.txt"])
        assertUsage(["--api-key", "k", "--api-key-file", "k.txt", "status"])
        assertUsage(["cli"])
        assertUsage(["cli", "link"], .unknownCommand)
        assertUsage(["cli", "status", "extra"])
        assertUsage(["update", "check", "--open", "now"])
        assertUsage(["playback"])
        assertUsage(["playback", "resume"], .unknownCommand)
        assertUsage(["dictation", "stop", "--full"])
        assertUsage(["history", "list", "--limit", "0"], .invalidArgument)
        assertUsage(["history", "list", "--limit", "many"], .invalidArgument)
        assertUsage(["history", "show"])
        assertUsage(["history", "show", "0"], .invalidArgument)
        assertUsage(["history", "copy", "x"], .invalidArgument)
        assertUsage(["history", "clear", "now"])
        assertUsage(["jobs", "retry"])
        assertUsage(["jobs", "discard", "a", "b"])
        assertUsage(["models", "download"])
        assertUsage(["models", "enable", "chirp"], .invalidArgument)
        assertUsage(["settings", "get"])
        assertUsage(["settings", "set", "tts.speed"])
        assertUsage(["settings", "set", "a", "b", "c"])
        assertUsage(["audio"])
        assertUsage(["network", "api"])
        assertUsage(["network", "api", "maybe"], .invalidArgument)
        assertUsage(["network", "port", "80"], .invalidArgument)
        assertUsage(["network", "port", "http"], .invalidArgument)
        assertUsage(["keys", "create"])
        assertUsage(["keys", "create", "x", "--scope", "admin"], .invalidArgument)
        assertUsage(["keys", "create", "x", "--scope", ","], .invalidArgument)
        assertUsage(["keys", "create", "x", "--expires", "tomorrow"], .invalidArgument)
        assertUsage(["keys", "create", "x", "--expires", "2026-02-30"], .invalidArgument)
        assertUsage(["keys", "create", "x", "--expires", "0d"], .invalidArgument)
        assertUsage(["keys", "rename", "x"])
        assertUsage(["app"])
        assertUsage(["app", "restart"], .unknownCommand)
        assertUsage(["doctor", "--full"])
        assertUsage(["--json=yes", "status"])
        assertUsage(["--port", "0", "status"], .invalidArgument)
        assertUsage(["--port", "99999", "status"], .invalidArgument)
        assertUsage(["--host", "a/b", "status"], .invalidArgument)
    }

    func testGlobalOptionsWorkAnywhereAndEnvironment() throws {
        let parsed = try CLIParser.parse(["status", "--json", "-y", "--launch", "--port=9000", "--host", "::1"],
                                         environment: ["VOICEHUB_SERVER_PORT": "8789"])
        XCTAssertTrue(parsed.options.json)
        XCTAssertTrue(parsed.options.yes)
        XCTAssertTrue(parsed.options.launch)
        XCTAssertEqual(parsed.options.port, 9000)
        XCTAssertEqual(parsed.options.host, "::1")
        XCTAssertFalse(parsed.options.isRemote)
        XCTAssertEqual(parsed.name, "status")
        XCTAssertTrue(parsed.options.portIsExplicit)
        XCTAssertEqual(try CLIParser.parse(["status"], environment: ["VOICEHUB_SERVER_PORT": "8789"]).options.port, 8789)
        XCTAssertTrue(try CLIParser.parse(["status"], environment: ["VOICEHUB_SERVER_PORT": "8789"]).options.portIsExplicit)
        let plain = try CLIParser.parse(["status"], environment: [:]).options
        XCTAssertEqual(plain.port, 8788)
        XCTAssertFalse(plain.portIsExplicit, "the default can follow the app (18788 for a test copy)")
        XCTAssertThrowsError(try CLIParser.parse(["status"], environment: ["VOICEHUB_SERVER_PORT": "nope"]))
        XCTAssertEqual(try CLIParser.parse(["models", "download", "large-v3"], environment: [:]).name, "models download")
    }

    func testAPIKeyPrecedenceKeepsLegacyTokenWorking() throws {
        func key(_ arguments: [String], _ environment: [String: String]) throws -> String? {
            try CLIParser.parse(arguments + ["status"], environment: environment).options.apiKey
        }
        XCTAssertNil(try key([], [:]))
        XCTAssertEqual(try key([], ["VOICEHUB_TOKEN": "legacy"]), "legacy")
        XCTAssertEqual(try key([], ["VOICEHUB_TOKEN": "legacy", "VOICEHUB_API_KEY": "named"]), "named")
        XCTAssertEqual(try key(["--token", "flag"], ["VOICEHUB_API_KEY": "named"]), "flag")
        XCTAssertEqual(try key(["--api-key", "k", "--token", "flag"], ["VOICEHUB_API_KEY": "named"]), "k")
        XCTAssertEqual(try key([], ["VOICEHUB_API_KEY": "", "VOICEHUB_TOKEN": "legacy"]), "legacy")
    }

    func testLoopbackHosts() {
        for host in ["127.0.0.1", "127.1.2.3", "localhost", "LOCALHOST", "::1", "[::1]"] {
            XCTAssertTrue(CLIHost.isLoopback(host), host)
        }
        for host in ["100.101.102.103", "192.0.2.1", "127.0.0", "127.0.0.256", "example.com"] {
            XCTAssertFalse(CLIHost.isLoopback(host), host)
        }
        var options = CLIGlobalOptions()
        XCTAssertFalse(options.isRemote)
        XCTAssertEqual(options.httpHost, "127.0.0.1")
        options.host = "100.101.102.103"
        XCTAssertTrue(options.isRemote)
    }

    func testWantsJSONStopsAtDoubleDash() {
        XCTAssertTrue(CLIParser.wantsJSON(["frob", "--json"]))
        XCTAssertFalse(CLIParser.wantsJSON(["speak", "--", "--json"]))
        XCTAssertFalse(CLIParser.wantsJSON(["status"]))
    }
}
