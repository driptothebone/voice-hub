import Foundation
import VoiceHubControl

// `voice-hub servers …` (#103): the Mac's list of speech servers, as in
// Settings → Models → Speech servers. The app does the work with the pane's
// own code (`servers.*` control commands); this file reads the arguments,
// the code, link or key (from stdin or a file, so none has to be typed into
// a chat), and prints what came back. Adding, pairing again and removing
// need --yes (#101), checked before anything is read or sent.

/// One `servers` subcommand.
public enum ServersCommand: Equatable {
    case list
    case found(seconds: Int?)
    /// `address`: `<host[:port]>` as typed; nil with a link.
    /// `serverID`: the server picked from `servers found` (`--server-id`).
    case add(address: String?, credential: ServerCredential, name: String?, serverID: String? = nil)
    case pairAgain(server: String, credential: ServerCredential)
    case rename(server: String, name: String)
    case move(server: String, up: Bool)
    case addressAdd(server: String, host: String)
    case addressRemove(server: String, host: String)
    case remove(server: String)
    case removeKey(server: String)
    case reset
    case check(server: String)
}

/// What proves this Mac to a server, and where it is read from.
public enum ServerCredential: Equatable {
    /// A one-time pairing code (`voice-hub --yes pair <name>` on the server).
    case code(SecretSource)
    /// A `voicehub://pair` link (it holds a code).
    case link(SecretSource)
    /// A key made by `voice-hub --yes keys create` on the server: never typed
    /// on the command line, only from a file or stdin.
    case key(SecretSource)

    var field: String {
        switch self {
        case .code: return "code"
        case .link: return "link"
        case .key: return "key"
        }
    }

    var source: SecretSource {
        switch self {
        case .code(let source), .link(let source), .key(let source): return source
        }
    }

    var noun: String {
        switch self {
        case .code: return "pairing code"
        case .link: return "pairing link"
        case .key: return "key"
        }
    }
}

public enum SecretSource: Equatable {
    case literal(String)
    case stdin
    case file(String)
}

extension ServersCommand {
    static let seconds = 1...30

    /// Builds the subcommand `name` ("servers add", …) from its arguments.
    static func parse(_ name: String, _ args: [String], _ tokens: CLIParser.Tokens) throws -> ServersCommand {
        switch name {
        case "servers list": return .list
        case "servers found":
            guard let text = tokens.value("--seconds") else { return .found(seconds: nil) }
            guard let value = Int(text), seconds.contains(value) else {
                throw ControlError(.invalidArgument, "--seconds must be a number from 1 to 30.")
            }
            return .found(seconds: value)
        case "servers add":
            let credential = try credential(tokens, link: true)
            let serverID = tokens.value("--server-id")
            if let serverID, serverID.trimmingCharacters(in: .whitespaces).isEmpty {
                throw ControlError(.badRequest, "--server-id needs the server_id that voice-hub servers found shows.",
                                   hint: "Run voice-hub servers add --help.")
            }
            if case .link = credential {
                guard args.isEmpty else {
                    throw ControlError(.badRequest, "A link already says where the server is: leave out <host[:port]>.",
                                       hint: "Run voice-hub servers add --help.")
                }
                guard serverID == nil else {
                    throw ControlError(.badRequest, "A link already names its server: leave out --server-id.",
                                       hint: "Run voice-hub servers add --help.")
                }
                return .add(address: nil, credential: credential, name: tokens.value("--name"))
            }
            guard let address = args.first else {
                throw ControlError(.badRequest, "Missing <host[:port]> for voice-hub servers add (or use --link).",
                                   hint: "Run voice-hub servers add --help.")
            }
            if serverID != nil, case .key = credential {
                throw ControlError(.badRequest, "--server-id goes with a code: a key is not sent to any server to check who it is.",
                                   hint: "Run voice-hub servers add --help.")
            }
            _ = try serverAddress(address)
            return .add(address: address, credential: credential, name: tokens.value("--name"), serverID: serverID)
        case "servers pair-again": return .pairAgain(server: args[0], credential: try credential(tokens, link: false))
        case "servers rename": return .rename(server: args[0], name: args[1])
        case "servers move":
            switch args[1].lowercased() {
            case "up": return .move(server: args[0], up: true)
            case "down": return .move(server: args[0], up: false)
            default: throw ControlError(.invalidArgument, "Use up or down.", hint: "Run voice-hub servers move --help.")
            }
        case "servers address":
            switch args[0].lowercased() {
            case "add": return .addressAdd(server: args[1], host: args[2])
            case "remove": return .addressRemove(server: args[1], host: args[2])
            default: throw ControlError(.invalidArgument, "Use add or remove.", hint: "Run voice-hub servers address --help.")
            }
        case "servers remove": return .remove(server: args[0])
        case "servers remove-key": return .removeKey(server: args[0])
        case "servers reset": return .reset
        case "servers check": return .check(server: args[0])
        default:
            throw ControlError(.unknownCommand, "Unknown command \(name).", hint: "Run voice-hub servers --help.")
        }
    }

    /// Exactly one of --code, --code-file, --link, --link-file (add only) or
    /// --key-file; `-` reads it from stdin.
    static func credential(_ tokens: CLIParser.Tokens, link: Bool) throws -> ServerCredential {
        func source(_ value: String, file: Bool) -> SecretSource {
            value == "-" ? .stdin : file ? .file(value) : .literal(value)
        }
        var given: [ServerCredential] = []
        if let value = tokens.value("--code") { given.append(.code(source(value, file: false))) }
        if let value = tokens.value("--code-file") { given.append(.code(source(value, file: true))) }
        if link, let value = tokens.value("--link") { given.append(.link(source(value, file: false))) }
        if link, let value = tokens.value("--link-file") { given.append(.link(source(value, file: true))) }
        if let value = tokens.value("--key-file") { given.append(.key(source(value, file: true))) }
        guard given.count == 1, let credential = given.first else {
            let options = link ? "--code, --link or --key-file" : "--code or --key-file"
            throw ControlError(.badRequest, given.isEmpty ? "Give one of \(options)." : "Give only one of \(options).",
                               hint: "Use - to read it from stdin, for example: voice-hub --yes servers add 100.64.0.7 --code -")
        }
        return credential
    }

    /// `100.64.0.7`, `100.64.0.7:18788`, `2001:db8::7` or `[2001:db8::7]:18788`.
    /// The address itself is checked by the app (numeric, never this Mac).
    public static func serverAddress(_ text: String) throws -> (host: String, port: Int?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        func port(_ text: Substring) throws -> Int {
            guard text.allSatisfy(\.isASCII), let port = Int(text), (1024...65535).contains(port) else {
                throw ControlError(.invalidArgument, "The server's port must be a number from 1024 to 65535.")
            }
            return port
        }
        if value.hasPrefix("[") {
            guard let close = value.firstIndex(of: "]") else {
                throw ControlError(.invalidArgument, "Write an IPv6 address with a port as [2001:db8::7]:8788.")
            }
            let host = String(value[value.index(after: value.startIndex)..<close])
            let rest = value[value.index(after: close)...]
            if rest.isEmpty { return (host, nil) }
            guard rest.hasPrefix(":") else {
                throw ControlError(.invalidArgument, "Write an IPv6 address with a port as [2001:db8::7]:8788.")
            }
            return (host, try port(rest.dropFirst()))
        }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2 { return (String(parts[0]), try port(parts[1])) }
        return (value, nil)
    }
}

extension CLISession {
    /// Pairing asks each address in turn, then the server, then checks it.
    static let serversPairingTimeout: TimeInterval = 120

    func servers(_ command: ServersCommand) throws -> CLIOutcome {
        // Linux: there is no list; say so before anything is read or sent.
        guard managesSpeechServers else { throw ControlServers.macOnly }
        switch command {
        case .list:
            let result = try call("servers.list").result
            return CLIOutcome(result: result, stdout: CLIServersRender.list(result))

        case .found(let seconds):
            let wait = seconds ?? 3
            progress.note("Looking on this network for \(wait) seconds…")
            let result = try call("servers.found", ["seconds": .int(wait)], timeout: TimeInterval(wait + 30)).result
            return CLIOutcome(result: result, stdout: CLIServersRender.found(result))

        case .add(let address, let credential, let name, let serverID):
            // #101: refused before the code, link or key is read or sent.
            try requireConsent(ControlConsent.commands["servers.add"] ?? "")
            var args: [String: JSONValue] = ["confirm": true]
            if let address {
                let parsed = try ServersCommand.serverAddress(address)
                args["host"] = .string(parsed.host)
                if let port = parsed.port { args["port"] = .int(port) }
            }
            if let name { args["name"] = .string(name) }
            // A found server: the app sends the code only to the server with this id.
            if let serverID { args["server_id"] = .string(serverID.trimmingCharacters(in: .whitespaces)) }
            args[credential.field] = .string(try readSecret(credential))
            progress.note("Checking the server…")
            let result = try call("servers.add", .object(args), timeout: Self.serversPairingTimeout).result
            return CLIOutcome(result: result, stdout: CLIServersRender.added(result))

        case .pairAgain(let server, let credential):
            try requireConsent(ControlConsent.commands["servers.pair_again"] ?? "")
            let args: JSONValue = .object(["server": .string(server), credential.field: .string(try readSecret(credential)),
                                           "confirm": true])
            progress.note("Checking the server…")
            let result = try call("servers.pair_again", args, timeout: Self.serversPairingTimeout).result
            return CLIOutcome(result: result, stdout: CLIServersRender.added(result))

        case .rename(let server, let name):
            let result = try call("servers.rename", ["server": .string(server), "name": .string(name)]).result
            return CLIOutcome(result: result, stdout: CLIServersRender.renamed(result))

        case .move(let server, let up):
            let result = try call("servers.move", ["server": .string(server), "direction": up ? "up" : "down"]).result
            return CLIOutcome(result: result, stdout: CLIServersRender.moved(result, up: up))

        case .addressAdd(let server, let host):
            progress.note("Checking \(host)…")
            let result = try call("servers.address_add", ["server": .string(server), "host": .string(host)], timeout: 60).result
            return CLIOutcome(result: result, stdout: CLIServersRender.server(result, "Added the address \(host)."))

        case .addressRemove(let server, let host):
            let result = try call("servers.address_remove", ["server": .string(server), "host": .string(host)]).result
            return CLIOutcome(result: result, stdout: CLIServersRender.server(result, "Removed the address \(host)."))

        case .remove(let server):
            try requireConsent(ControlConsent.commands["servers.remove"] ?? "")
            let result = try call("servers.remove", ["server": .string(server), "confirm": true]).result
            return CLIOutcome(result: result, stdout: CLIServersRender.removed(result))

        case .removeKey(let server):
            try confirm("This deletes this Mac's key for speech server \(server) from the Keychain. The server stays in the list.")
            let result = try call("servers.remove_key", ["server": .string(server), "confirm": true]).result
            return CLIOutcome(result: result, stdout: CLIServersRender.keyRemoved(result))

        case .reset:
            try confirm("This replaces the saved speech-server list, which this version can't read, with an empty one.")
            let result = try call("servers.reset", ["confirm": true]).result
            return CLIOutcome(result: result, stdout: "The speech-server list was reset: it is empty, and speech runs on this Mac.")

        case .check(let server):
            progress.note("Checking \(server)…")
            let result = try call("servers.check", ["server": .string(server)], timeout: 60).result
            return CLIOutcome(result: result, stdout: CLIServersRender.checked(result))
        }
    }

    /// The code, link or key: given on the command line (codes and links
    /// only), the first line of stdin (`-`) or of a file (at most 4 KiB).
    /// Errors never contain what was read.
    func readSecret(_ credential: ServerCredential) throws -> String {
        let noun = credential.noun
        let text: String
        switch credential.source {
        case .literal(let value):
            text = value
        case .stdin:
            if console.stdinIsTerminal, !options.json { console.writeErr("\(noun.prefix(1).uppercased() + noun.dropFirst()): ") }
            text = console.readLine() ?? ""
        case .file(let path):
            if let size = system.fileSize(path), size > 4096 {
                throw ControlError(.invalidArgument, "\(path) is larger than 4 KiB; it should hold one \(noun).")
            }
            do {
                text = String(decoding: try system.readFile(path), as: UTF8.self)
            } catch {
                throw ControlError(.invalidArgument, "Cannot read \(path). Check that it exists and is readable.")
            }
        }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // A file from `voice-hub --yes pair --to-file` holds the code, then the link.
        let link: String? = {
            guard case .link = credential else { return nil }
            return lines.first { $0.lowercased().hasPrefix("voicehub:") }
        }()
        let line = link ?? lines.first ?? ""
        guard !line.isEmpty else {
            if case .file(let path) = credential.source { throw ControlError(.invalidArgument, "\(path) holds no \(noun).") }
            throw ControlError(.invalidArgument, "No \(noun) was given.")
        }
        return line
    }
}

/// Human-readable `servers` output. `--json` prints the app's result as it is.
enum CLIServersRender {
    static func list(_ r: JSONValue) -> String {
        if r["list_unreadable"]?.boolValue == true {
            return "The saved speech-server list can't be read by this version. It was kept as it is, and speech runs on this Mac.\nTo start a new list: voice-hub --yes servers reset"
        }
        let servers = r["servers"]?.arrayValue ?? []
        let engine = r["speech_engine"]?.stringValue == "servers"
            ? "Speech runs on: the speech servers below, first one first (this Mac when none answers)."
            : "Speech runs on: this Mac (voice-hub settings set speech.engine servers to use the list)."
        if servers.isEmpty {
            return engine + "\nNo speech servers. Add one with: voice-hub --yes servers add <ip> --code -"
        }
        return ([engine] + servers.map(line)).joined(separator: "\n")
    }

    static func line(_ server: JSONValue) -> String {
        let position = server["position"]?.intValue.map(String.init) ?? "?"
        let name = server["display_name"]?.stringValue ?? "?"
        let id = server["id"]?.stringValue ?? "?"
        let addresses = (server["addresses"]?.arrayValue ?? []).map { address -> String in
            let host = address["host"]?.stringValue ?? "?"
            let network = address["network"]?.stringValue == "tailscale" ? "Tailscale" : "Local network"
            return "\(host) (\(network), \(address["source"]?.stringValue ?? "?"))"
        }
        var parts = ["\(position). \(name)", "id \(id)", "port \(server["port"]?.intValue.map(String.init) ?? "?")"]
        parts.append(addresses.isEmpty ? "no address" : addresses.joined(separator: ", "))
        parts.append(server["has_key"]?.boolValue == true ? "key saved" : "no key")
        if server["bound"]?.boolValue != true { parts.append("older server (not bound)") }
        if server["damaged"]?.boolValue == true { parts.append("damaged: never used") }
        return parts.joined(separator: " · ")
    }

    static func light(_ light: JSONValue?) -> String {
        let title = light?["title"]?.stringValue ?? "?"
        guard let detail = light?["detail"]?.stringValue, !detail.isEmpty else { return title }
        return "\(title): \(detail)"
    }

    static func found(_ r: JSONValue) -> String {
        let servers = r["servers"]?.arrayValue ?? []
        if servers.isEmpty {
            return "No speech servers found on this network in \(r["seconds"]?.intValue ?? 0) seconds. Add one by its address: voice-hub --yes servers add <ip> --code -"
        }
        return (["Found on this network:"] + servers.map { server -> String in
            let name = server["name"]?.stringValue ?? "?"
            let platform = server["platform"]?.stringValue.map { $0 == "linux" ? " (Linux)" : " (Mac)" } ?? ""
            let host = server["host"]?.stringValue
            let address = host.map { h in h.contains(":") ? "[\(h)]" : h }.map { "\($0):\(server["port"]?.intValue ?? 8788)" }
            var text = "  \(name)\(platform) · \(address ?? "address not known yet")"
            if let added = server["added"]?.stringValue {
                text += " · already added (\(added))"
            } else if server["pairing"]?.boolValue == true, let address {
                // --server-id: the code goes only to this server, even if another one answers at that address by then.
                let id = server["server_id"]?.stringValue.map { " --server-id \($0)" } ?? ""
                text += " · waiting for a device: voice-hub --yes servers add \(address)\(id) --code -"
            } else {
                text += " · not waiting for a device"
            }
            return text
        }).joined(separator: "\n")
    }

    static func added(_ r: JSONValue) -> String {
        let name = r["server"]?["display_name"]?.stringValue ?? "the server"
        let first = r["outcome"]?.stringValue == "paired_again"
            ? "Paired \(name) again: this Mac's key for it is replaced."
            : "Added \(name) (id \(r["server"]?["id"]?.stringValue ?? "?")). Speech runs on the speech servers."
        return first + "\n" + light(r["light"])
    }

    static func renamed(_ r: JSONValue) -> String {
        var text = "The server is now called \(r["server"]?["display_name"]?.stringValue ?? "?")."
        if let other = r["duplicate_of"]?.stringValue { text += " Another server is called \(other) too." }
        return text
    }

    static func moved(_ r: JSONValue, up: Bool) -> String {
        let name = r["server"]?["display_name"]?.stringValue ?? "?"
        guard r["moved"]?.boolValue == true else { return "\(name) is already \(up ? "first" : "last")." }
        return "\(name) is now number \(r["server"]?["position"]?.intValue ?? 0)."
    }

    static func server(_ r: JSONValue, _ lead: String) -> String {
        lead + "\n" + line(r["server"] ?? .null)
    }

    static func removed(_ r: JSONValue) -> String {
        let name = r["removed"]?["display_name"]?.stringValue ?? "the server"
        // Only the name the server gave for this very key goes into a revoke
        // command; unknown (null) names no key at all.
        let revoke: String
        if let key = r["key_name"]?.stringValue, !key.isEmpty {
            revoke = "To stop that key working on the server too, run there: voice-hub --yes keys revoke \(key)"
        } else {
            revoke = "This Mac doesn't know that key's name on the server. To stop it working there too, find it on the server with voice-hub keys list (its last use), then run there: voice-hub --yes keys revoke <name>"
        }
        // The list no longer names the key, but the Keychain refused to
        // delete it: never reported as deleted.
        guard r["key_deleted"]?.boolValue != false else {
            return "Removed \(name). Key stays in the Keychain for now; Voice Hub removes it on the next change. " + revoke
        }
        return "Removed \(name) and this Mac's key for it. " + revoke
    }

    static func keyRemoved(_ r: JSONValue) -> String {
        let name = r["server"]?["display_name"]?.stringValue ?? "the server"
        let id = r["server"]?["id"]?.stringValue ?? "<server>"
        let pairAgain = "Pair it again with: voice-hub --yes servers pair-again \(id) --code -"
        // An earlier item of this server that the Keychain kept may still
        // hold a key: never reported as deleted.
        guard r["key_deleted"]?.boolValue != false else {
            return "\(name) stays in the list without a key. A copy of the key stays in the Keychain for now; Voice Hub removes it on the next change. " + pairAgain
        }
        return "Deleted this Mac's key for \(name); it stays in the list. " + pairAgain
    }

    static func checked(_ r: JSONValue) -> String {
        "\(r["server"]?["display_name"]?.stringValue ?? "?"): " + light(r["light"])
    }
}
