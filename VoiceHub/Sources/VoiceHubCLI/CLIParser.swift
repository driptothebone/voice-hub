import Foundation
import VoiceHubControl

extension CLICommand {
    /// False for the commands that print text and talk to nothing (help,
    /// version); every other command may use a transport, so a key given to
    /// it needs consent first.
    var usesTransport: Bool {
        switch self {
        case .help, .version: return false
        default: return true
        }
    }
}

/// One thing the voice-hub command can do, built from the command line.
public enum CLICommand: Equatable {
    /// Help for a command path; empty = the top-level help.
    case help([String])
    case version
    case status
    case voices(engine: String?)
    case languages
    case transcribe(file: String, language: String?, model: String?)
    /// `transcribe --job ID`: wait for a transcription job that was already
    /// submitted (for example by a run that was interrupted) and print its text.
    case transcribeJob(String)
    /// `play`: synthesize over the API and play it here with afplay.
    case speak(text: String, voice: String?, out: String?, play: Bool)
    /// `speak --selection`: the Speak button (the Speak box's text, else the
    /// text selected in the app used last).
    case speakSelection
    case playbackPause
    case playbackStop
    case dictationStart
    case dictationStop(insert: Bool, wait: Bool)
    case dictationToggle
    case dictationCancel
    case dictationInsertLast
    case historyList(limit: Int?, full: Bool)
    case historyShow(HistoryReference)
    case historyCopy(index: Int)
    case historyCopyLast
    case historyClear
    case jobsList
    case jobsRetry(String)
    case jobsDiscard(String)
    case jobsInsert(String)
    case modelsList
    case modelsInstall(String, repair: Bool)
    case modelsVerify(String)
    case modelsRemove(String)
    case modelsCancel
    case modelsEnable(String, enabled: Bool)
    case settingsList
    case settingsGet(String)
    case settingsSet(String, String)
    case audioDevices
    case networkStatus
    /// A `settings.set` of a `network.*` key, then the network status.
    case networkSet(key: String, value: String)
    case networkAccessLog(limit: Int?)
    case keysList
    /// `toFile`: the secret goes to a new private file instead of stdout.
    case keysCreate(name: String, scopes: [String], expires: KeyExpiry, toFile: String?)
    case keysRevoke(String)
    case keysRename(String, to: String)
    /// `pair <client-name>`: a one-time code (and link) for one device (#96).
    /// `toFile`: the code and link go to a new private file instead of the terminal.
    case pair(client: String, toFile: String?)
    /// `pair --cancel`: end the code that is waiting, like Settings' Cancel.
    case pairCancel
    /// `cli status|install|remove` (#101): the `~/.local/bin/voice-hub` link.
    case cliStatus
    case cliInstall
    case cliRemove
    /// `servers …` (#103): the Mac's list of speech servers (CLIServers.swift).
    case servers(ServersCommand)
    case storage
    case updateCheck(open: Bool)
    case appLaunch
    case appOpen
    case appQuit
    case appRelaunch
    case appInfo
    case doctor(deep: Bool)
}

public enum HistoryReference: Equatable {
    case index(Int)
    case id(String)
}

/// `keys create --expires`: the end of a day (local time), a number of days
/// from now, or never.
public enum KeyExpiry: Equatable {
    case never
    case endOfDay(year: Int, month: Int, day: Int)
    case days(Int)

    public static func parse(_ text: String) throws -> KeyExpiry {
        let value = text.trimmingCharacters(in: .whitespaces).lowercased()
        if value == "never" { return .never }
        if value.hasSuffix("d"), let days = Int(value.dropLast()), value.dropLast().allSatisfy(\.isNumber) {
            guard (1...36_500).contains(days) else {
                throw ControlError(.invalidArgument, "--expires needs at least 1 day (for example 30d).")
            }
            return .days(days)
        }
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
           let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) {
            // Reject impossible dates such as 2026-02-30 instead of rolling over.
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            let components = DateComponents(year: year, month: month, day: day, hour: 12)
            if let date = calendar.date(from: components),
               calendar.dateComponents([.year, .month, .day], from: date) == DateComponents(year: year, month: month, day: day) {
                return .endOfDay(year: year, month: month, day: day)
            }
        }
        throw ControlError(.invalidArgument, "--expires must be a date (YYYY-MM-DD), a number of days (for example 30d), or never.")
    }

    /// The expiry instant, or nil for never.
    public func date(now: Date, timeZone: TimeZone) -> Date? {
        switch self {
        case .never: return nil
        case .days(let days): return Date(timeIntervalSince1970: (now.timeIntervalSince1970 + Double(days) * 86_400).rounded(.down))
        case .endOfDay(let year, let month, let day):
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 23, minute: 59, second: 59))
        }
    }

    /// What `keys.create` takes: an ISO-8601 UTC instant, or null. A date
    /// already past is a usage error.
    public func wireValue(now: Date, timeZone: TimeZone) throws -> JSONValue {
        guard let date = date(now: now, timeZone: timeZone) else { return .null }
        guard date > now else { throw ControlError(.invalidArgument, "The expiry date is in the past.") }
        return .string(CLITime.iso(date))
    }
}

/// Options that work with every command.
public struct CLIGlobalOptions: Equatable {
    public var json = false
    public var yes = false
    public var launch = false
    /// nil = this Mac: the control channel first, then 127.0.0.1.
    public var host: String?
    /// The HTTP API port. It is used only for HTTP: with --host, or for the
    /// 127.0.0.1 fallback when the local control channel is not reachable.
    public var port = 8788
    /// --port or VOICEHUB_SERVER_PORT was given. Otherwise the local fallback
    /// uses the default port of the app the command belongs to (18788 for a
    /// `.candidate` test copy, like the app's own `Paths.serverPort`).
    public var portIsExplicit = false
    /// For another device's HTTP API. Never printed.
    public var apiKey: String?

    /// `--api-key-file FILE|-`: read the key from a file or stdin (#101), so
    /// it never has to be typed on a command line. Resolved by the runner.
    public var apiKeyFile: String?

    /// The key was handed to this command on its command line (`--api-key`,
    /// `--token` or `--api-key-file`), as opposed to coming from the
    /// environment (VOICEHUB_API_KEY, VOICEHUB_TOKEN). Either way a key is
    /// used only with `--yes` (#101); this one is refused before anything is
    /// read or sent, the environment's when an HTTP request would carry it.
    public var apiKeyIsExplicit = false

    public init() {}

    /// `--host` names another device (not this Mac's loopback).
    public var isRemote: Bool { host.map { !CLIHost.isLoopback($0) } ?? false }
    /// The host for HTTP requests.
    public var httpHost: String { host ?? "127.0.0.1" }
}

public struct CLIInvocation: Equatable {
    public var options: CLIGlobalOptions
    public var command: CLICommand
    /// The command words as typed, e.g. "models download" (for messages).
    public var name: String
}

public enum CLIHost {
    public static func isLoopback(_ host: String) -> Bool {
        let value = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if value == "localhost" || value == "::1" || value == "0:0:0:0:0:0:0:1" { return true }
        let octets = value.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets[0] == "127" && octets.allSatisfy { UInt8($0) != nil }
    }
}

public enum CLIParser {
    static let globalValueFlags: Set<String> = ["--host", "--port", "--api-key", "--token", "--api-key-file"]
    static let globalBoolFlags: Set<String> = ["--json", "--yes", "--launch", "--help", "--version"]
    static let commandValueFlags: Set<String> = ["--engine", "--language", "--model", "--voice", "--out",
                                                 "--limit", "--scope", "--expires", "--job", "--to-file",
                                                 // #103 `servers`: a key is only ever read from a file or stdin.
                                                 "--code", "--code-file", "--link", "--link-file", "--key-file",
                                                 "--name", "--seconds", "--server-id"]
    static let commandBoolFlags: Set<String> = ["--insert", "--wait", "--full", "--deep", "--play",
                                                "--cancel", "--open", "--selection"]
    static let aliases = ["-y": "--yes", "-h": "--help"]

    /// Whether `--json` appears before any `--`, so even a parse error can be
    /// reported as JSON.
    public static func wantsJSON(_ arguments: [String]) -> Bool {
        for argument in arguments {
            if argument == "--" { return false }
            if argument == "--json" { return true }
        }
        return false
    }

    public static func parse(_ arguments: [String], environment: [String: String]) throws -> CLIInvocation {
        let tokens = try tokenize(arguments)
        var options = CLIGlobalOptions()
        options.json = tokens.has("--json")
        options.yes = tokens.has("--yes")
        options.launch = tokens.has("--launch")
        if let host = tokens.value("--host") {
            guard !host.contains("/"), !host.contains("@"), !host.contains("?"), !host.contains("#"),
                  !host.contains(" ") else {
                throw ControlError(.invalidArgument, "--host must be a host name or an IP address.")
            }
            _ = try CLIRequest.baseURL(host: host, port: 8788)
            options.host = host
        }
        if let port = tokens.value("--port") {
            options.port = try parsePort(port, name: "--port")
            options.portIsExplicit = true
        } else if let port = environment["VOICEHUB_SERVER_PORT"], !port.isEmpty {
            options.port = try parsePort(port, name: "VOICEHUB_SERVER_PORT")
            options.portIsExplicit = true
        }
        options.apiKey = [tokens.value("--api-key"), tokens.value("--token"),
                          environment["VOICEHUB_API_KEY"], environment["VOICEHUB_TOKEN"]]
            .compactMap { $0 }.first { !$0.isEmpty }
        options.apiKeyIsExplicit = tokens.has("--api-key") || tokens.has("--token") || tokens.has("--api-key-file")
        if let file = tokens.value("--api-key-file") {
            guard !tokens.has("--api-key"), !tokens.has("--token") else {
                throw ControlError(.badRequest, "Use --api-key-file or --api-key, not both.",
                                   hint: "Run voice-hub --help.")
            }
            options.apiKeyFile = file
        }
        let (command, name) = try command(tokens)
        return CLIInvocation(options: options, command: command, name: name)
    }

    // MARK: Tokens

    struct Tokens {
        var flags: [String: String] = [:]
        var flagOrder: [String] = []
        var positionals: [String] = []

        func has(_ flag: String) -> Bool { flags[flag] != nil }
        func value(_ flag: String) -> String? { flags[flag] }
    }

    /// Flags may appear anywhere (before or after the command); everything
    /// after `--` is a plain argument, so text may start with a dash.
    static func tokenize(_ arguments: [String]) throws -> Tokens {
        var tokens = Tokens()
        var index = 0
        var onlyPositionals = false
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if onlyPositionals || argument == "-" || !argument.hasPrefix("-") {
                tokens.positionals.append(argument)
                continue
            }
            if argument == "--" { onlyPositionals = true; continue }
            var name = argument
            var inline: String?
            if argument.hasPrefix("--"), let equals = argument.firstIndex(of: "=") {
                name = String(argument[..<equals])
                inline = String(argument[argument.index(after: equals)...])
            }
            name = aliases[name] ?? name
            if globalValueFlags.contains(name) || commandValueFlags.contains(name) {
                let value: String
                if let inline {
                    value = inline
                } else {
                    guard index < arguments.count, !arguments[index].hasPrefix("--") else {
                        throw ControlError(.badRequest, "Missing value for \(name).", hint: "Run voice-hub --help.")
                    }
                    value = arguments[index]
                    index += 1
                }
                guard !value.isEmpty else {
                    throw ControlError(.badRequest, "Missing value for \(name).", hint: "Run voice-hub --help.")
                }
                if tokens.flags[name] == nil { tokens.flagOrder.append(name) }
                tokens.flags[name] = value
            } else if globalBoolFlags.contains(name) || commandBoolFlags.contains(name) {
                guard inline == nil else {
                    throw ControlError(.badRequest, "\(name) does not take a value.", hint: "Run voice-hub --help.")
                }
                if tokens.flags[name] == nil { tokens.flagOrder.append(name) }
                tokens.flags[name] = "true"
            } else {
                throw ControlError(.badRequest, "Unknown option \(name).", hint: "Run voice-hub --help. Put -- before text that starts with a dash.")
            }
        }
        return tokens
    }

    // MARK: Commands

    static func command(_ tokens: Tokens) throws -> (CLICommand, String) {
        if tokens.has("--version") { return (.version, "version") }
        if tokens.has("--help") { return (.help(try helpTopic(tokens.positionals)), "help") }
        guard let first = tokens.positionals.first else { return (.help([]), "help") }
        if first == "help" { return (.help(try helpTopic(Array(tokens.positionals.dropFirst()))), "help") }
        let (spec, rest) = try lookup(tokens.positionals)
        for flag in tokens.flagOrder where !globalValueFlags.contains(flag) && !globalBoolFlags.contains(flag) {
            guard spec.optionFlags.contains(flag) else {
                throw ControlError(.badRequest, "Option \(flag) does not apply to voice-hub \(spec.name).",
                                   hint: "Run voice-hub \(spec.name) --help.")
            }
        }
        if rest.count < spec.minimumArguments {
            throw ControlError(.badRequest, "Missing \(spec.arguments) for voice-hub \(spec.name).",
                               hint: "Run voice-hub \(spec.name) --help.")
        }
        if rest.count > spec.maximumArguments, spec.name != "speak" {
            throw ControlError(.badRequest, "Unexpected argument \"\(rest[spec.maximumArguments])\" for voice-hub \(spec.name).",
                               hint: "Run voice-hub \(spec.name) --help.")
        }
        return (try build(spec.name, rest, tokens), spec.name)
    }

    /// The command path for `help …` / `… --help`; extra words (an id, a
    /// file) are ignored so `voice-hub models download x --help` works.
    static func helpTopic(_ words: [String]) throws -> [String] {
        guard let first = words.first else { return [] }
        if CLISpecs.command([first]) != nil { return [first] }
        guard CLISpecs.group(first) != nil else {
            throw ControlError(.unknownCommand, "Unknown command \(first).", hint: "Run voice-hub --help to see every command.")
        }
        guard words.count > 1 else { return [first] }
        guard CLISpecs.command([first, words[1]]) != nil else {
            throw unknownSubcommand(first, words[1])
        }
        return [first, words[1]]
    }

    static func lookup(_ words: [String]) throws -> (CLICommandSpec, [String]) {
        let first = words[0]
        if let spec = CLISpecs.command([first]) { return (spec, Array(words.dropFirst())) }
        guard let group = CLISpecs.group(first) else {
            throw ControlError(.unknownCommand, "Unknown command \(first).", hint: "Run voice-hub --help to see every command.")
        }
        guard words.count > 1 else {
            throw ControlError(.badRequest, "voice-hub \(first) needs a subcommand: \(group.subcommands.joined(separator: ", ")).",
                               hint: "Run voice-hub \(first) --help.")
        }
        guard let spec = CLISpecs.command([first, words[1]]) else { throw unknownSubcommand(first, words[1]) }
        return (spec, Array(words.dropFirst(2)))
    }

    static func unknownSubcommand(_ group: String, _ word: String) -> ControlError {
        let choices = CLISpecs.group(group)?.subcommands.joined(separator: ", ") ?? ""
        return ControlError(.unknownCommand, "Unknown \(group) subcommand \(word). Choose one of: \(choices).",
                            hint: "Run voice-hub \(group) --help.")
    }

    static func build(_ name: String, _ args: [String], _ tokens: Tokens) throws -> CLICommand {
        switch name {
        case "status": return .status
        case "voices":
            let engine = tokens.value("--engine")?.lowercased()
            if let engine, !["kokoro", "piper"].contains(engine) {
                throw ControlError(.invalidArgument, "--engine must be kokoro or piper.")
            }
            return .voices(engine: engine)
        case "languages": return .languages
        case "transcribe":
            if let job = tokens.value("--job") {
                guard args.isEmpty, !tokens.has("--language"), !tokens.has("--model") else {
                    throw ControlError(.badRequest, "Use --job on its own: the job already has its audio, language and model.",
                                       hint: "Run voice-hub transcribe --help.")
                }
                // The id becomes part of the /jobs/<id> path, so only the
                // characters of a job id are taken (never "/", "?" or "#").
                guard isJobID(job) else {
                    throw ControlError(.invalidArgument, "--job takes the job id that voice-hub transcribe printed (letters, digits and dashes).",
                                       hint: "Run voice-hub transcribe --help.")
                }
                return .transcribeJob(job)
            }
            guard let file = args.first else {
                throw ControlError(.badRequest, "Missing <file> for voice-hub transcribe.",
                                   hint: "Run voice-hub transcribe --help.")
            }
            let language = tokens.value("--language")?.lowercased()
            if let language, !["auto", "en", "fr", "es"].contains(language) {
                throw ControlError(.invalidArgument, "--language must be auto, en, fr or es.")
            }
            return .transcribe(file: file, language: language, model: tokens.value("--model"))
        case "speak":
            if tokens.has("--selection") {
                guard args.isEmpty, !tokens.has("--voice"), !tokens.has("--out"), !tokens.has("--play") else {
                    throw ControlError(.badRequest, "Use --selection on its own: it reads what the Speak button reads, with your voice settings.",
                                       hint: "Run voice-hub speak --help.")
                }
                return .speakSelection
            }
            guard !args.isEmpty else {
                throw ControlError(.badRequest, "Missing \"<text>\" for voice-hub speak (or use --selection).",
                                   hint: "Run voice-hub speak --help.")
            }
            // Unquoted words are joined, so `voice-hub speak Hello there` works.
            let text = args.joined(separator: " ")
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ControlError(.invalidArgument, "The text to speak is empty.")
            }
            let out = tokens.value("--out")
            if let out, !out.lowercased().hasSuffix(".wav") {
                throw ControlError(.invalidArgument, "The --out file name must end in .wav.")
            }
            if out != nil && tokens.has("--play") {
                throw ControlError(.badRequest, "Use --out or --play, not both.")
            }
            return .speak(text: text, voice: tokens.value("--voice"), out: out, play: tokens.has("--play"))
        case "playback pause": return .playbackPause
        case "playback stop": return .playbackStop
        case "dictation start": return .dictationStart
        case "dictation stop": return .dictationStop(insert: tokens.has("--insert"), wait: tokens.has("--wait"))
        case "dictation toggle": return .dictationToggle
        case "dictation cancel": return .dictationCancel
        case "dictation insert-last": return .dictationInsertLast
        case "history list": return .historyList(limit: try limit(tokens), full: tokens.has("--full"))
        case "history show":
            if let index = Int(args[0]) {
                guard index >= 1 else { throw ControlError(.invalidArgument, "The entry number starts at 1 (the newest).") }
                return .historyShow(.index(index))
            }
            return .historyShow(.id(args[0]))
        case "history copy":
            guard let first = args.first else { return .historyCopyLast }
            guard let index = Int(first), index >= 1 else {
                throw ControlError(.invalidArgument, "The entry number must be 1 or more (1 is the newest).")
            }
            return .historyCopy(index: index)
        case "history copy-last": return .historyCopyLast
        case "history clear": return .historyClear
        case "jobs list": return .jobsList
        case "jobs retry": return .jobsRetry(args[0])
        case "jobs discard": return .jobsDiscard(args[0])
        case "jobs insert": return .jobsInsert(args[0])
        case "models list": return .modelsList
        case "models download": return .modelsInstall(args[0], repair: false)
        case "models repair": return .modelsInstall(args[0], repair: true)
        case "models verify": return .modelsVerify(args[0])
        case "models remove": return .modelsRemove(args[0])
        case "models cancel": return .modelsCancel
        case "models enable", "models disable":
            let engine = args[0].lowercased()
            guard ["whisper", "kokoro", "piper"].contains(engine) else {
                throw ControlError(.invalidArgument, "The engine must be whisper, kokoro or piper.")
            }
            return .modelsEnable(engine, enabled: name == "models enable")
        case "settings list": return .settingsList
        case "settings get": return .settingsGet(args[0])
        case "settings set": return .settingsSet(args[0], args[1])
        case "audio devices": return .audioDevices
        case "network status": return .networkStatus
        case "network api": return .networkSet(key: "network.api", value: try onOff(args[0]))
        case "network lan": return .networkSet(key: "network.lan", value: try onOff(args[0]))
        case "network tailscale": return .networkSet(key: "network.tailscale", value: try onOff(args[0]))
        case "network require-key": return .networkSet(key: "network.require_key_local", value: try onOff(args[0]))
        case "network port":
            guard let port = Int(args[0]), (1024...65535).contains(port) else {
                throw ControlError(.invalidArgument, "The port must be a number from 1024 to 65535.")
            }
            return .networkSet(key: "network.port", value: String(port))
        case "network access-log": return .networkAccessLog(limit: try limit(tokens))
        case "keys list": return .keysList
        case "keys create":
            let scopes = try tokens.value("--scope").map(parseScopes) ?? ["stt", "tts"]
            let expires = try tokens.value("--expires").map(KeyExpiry.parse) ?? .never
            return .keysCreate(name: args[0], scopes: scopes, expires: expires, toFile: try toFile(tokens))
        case "keys revoke": return .keysRevoke(args[0])
        case "keys rename": return .keysRename(args[0], to: args[1])
        case "pair":
            if tokens.has("--cancel") {
                guard args.isEmpty, !tokens.has("--to-file") else {
                    throw ControlError(.badRequest, "Use --cancel on its own: it ends the code that is waiting, whoever it is for.",
                                       hint: "Run voice-hub pair --help.")
                }
                return .pairCancel
            }
            guard let client = args.first else {
                throw ControlError(.badRequest, "Missing <client-name> for voice-hub pair.", hint: "Run voice-hub pair --help.")
            }
            return .pair(client: client, toFile: try toFile(tokens))
        case "cli status": return .cliStatus
        case "cli install": return .cliInstall
        case "cli remove": return .cliRemove
        case _ where name.hasPrefix("servers "): return .servers(try ServersCommand.parse(name, args, tokens))
        case "storage": return .storage
        case "update check": return .updateCheck(open: tokens.has("--open"))
        case "app launch": return .appLaunch
        case "app open": return .appOpen
        case "app quit": return .appQuit
        case "app relaunch": return .appRelaunch
        case "app info": return .appInfo
        case "doctor": return .doctor(deep: tokens.has("--deep"))
        default:
            throw ControlError(.unknownCommand, "Unknown command \(name).", hint: "Run voice-hub --help.")
        }
    }

    // MARK: Values

    static func parsePort(_ text: String, name: String) throws -> Int {
        guard let port = Int(text), (1...65535).contains(port) else {
            throw ControlError(.invalidArgument, "\(name) must be a number from 1 to 65535.")
        }
        return port
    }

    /// An API job id as Voice Hub prints it (a UUID): 1 to 64 ASCII letters,
    /// digits and dashes.
    static func isJobID(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 64
            && text.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }
    }

    /// `--to-file FILE`: a new file for a secret. `-` (stdout) is the default
    /// already, so it is refused here.
    static func toFile(_ tokens: Tokens) throws -> String? {
        guard let path = tokens.value("--to-file") else { return nil }
        guard path != "-" else {
            throw ControlError(.invalidArgument, "--to-file needs a file name; without it the secret goes to stdout.")
        }
        return path
    }

    static func limit(_ tokens: Tokens) throws -> Int? {
        guard let text = tokens.value("--limit") else { return nil }
        guard let value = Int(text), (1...10_000).contains(value) else {
            throw ControlError(.invalidArgument, "--limit must be a number from 1 to 10000.")
        }
        return value
    }

    /// on/off and the usual synonyms; sent to the app as "on" or "off".
    static func onOff(_ text: String) throws -> String {
        switch text.lowercased() {
        case "on", "true", "yes", "1": return "on"
        case "off", "false", "no", "0": return "off"
        default: throw ControlError(.invalidArgument, "Use on or off.")
        }
    }

    static func parseScopes(_ text: String) throws -> [String] {
        let scopes = Set(text.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            .subtracting([""])
        guard !scopes.isEmpty, scopes.isSubset(of: ["stt", "tts"]) else {
            throw ControlError(.invalidArgument, "--scope must be stt, tts or stt,tts.")
        }
        return scopes.sorted()
    }
}
