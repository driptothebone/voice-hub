import Foundation
import VoiceHubControl

/// servers.* (#103): Settings → Models → Speech servers on the control
/// channel, run by `SpeechServerCommands` (the pane's own code). Adding,
/// pairing again and removing need `confirm: true` (the CLI's `--yes`,
/// #101); removing a key and resetting the list are destructive and need it
/// too. The work runs on a background queue: a server that does not answer
/// holds only this request, never the main thread. Results never hold a
/// key, a code or a link.
enum ServersControlCommands {
    /// The app's list, Keychain and network; nil where there are none (tests
    /// swap it for a scratch store and an in-memory key store).
    static var make: () -> SpeechServerCommands? = {
        #if canImport(Security) && canImport(SystemConfiguration)
        return SpeechServerCommands.live()
        #else
        return nil
        #endif
    }

    /// The queue the commands run on.
    static var work = DispatchQueue(label: "voicehub.control.servers", qos: .userInitiated, attributes: .concurrent)

    static let handlers: [String: ControlCommandHandler] = [
        "servers.list": { call in run(call) { $0.list() } },
        "servers.found": found,
        "servers.add": add,
        "servers.pair_again": pairAgain,
        "servers.rename": rename,
        "servers.move": move,
        "servers.address_add": { call in address(call, add: true) },
        "servers.address_remove": { call in address(call, add: false) },
        "servers.remove": remove,
        "servers.remove_key": removeKey,
        "servers.reset": reset,
        "servers.check": { call in
            guard let server = call.requiredString("server") else { return }
            run(call) { try $0.check(server) }
        },
    ]

    // MARK: Handlers

    private static func found(_ call: ControlCall) {
        let seconds: Int
        switch call.args["seconds"] {
        case nil, .null?: seconds = SpeechServerCommands.defaultFoundSeconds
        case let value?:
            guard let whole = value.intValue else {
                call.reply.fail(.invalidArgument, "seconds must be a whole number from 1 to 30.")
                return
            }
            seconds = whole
        }
        run(call) { try $0.found(seconds: seconds) }
    }

    /// `{host, port?, code | key, name?, server_id?}` or `{link, name?}`, and
    /// `confirm`. `server_id` (from `servers.found`, with a code only): the
    /// code goes only to the server at that address whose id it is.
    private static func add(_ call: ControlCall) {
        guard call.consented(ControlConsent.commands["servers.add"] ?? "") else { return }
        let name = call.string("name") ?? ""
        let given = ["code", "link", "key"].filter { call.string($0) != nil }
        guard given.count == 1 else {
            call.reply.fail(.invalidArgument, "Give one of code, link or key.", hint: "voice-hub servers add --help")
            return
        }
        let serverID = call.string("server_id")
        guard serverID == nil || given == ["code"] else {
            call.reply.fail(.invalidArgument, "server_id goes with a host and a code: a link names its server, and a key is not sent to any server.",
                            hint: "voice-hub servers add --help")
            return
        }
        let port: Int?
        switch call.args["port"] {
        case nil, .null?: port = nil
        case let value?:
            guard let number = value.intValue else {
                call.reply.fail(.invalidArgument, ServerFormError.invalidPort.messageKey)
                return
            }
            port = number
        }
        if let link = call.string("link") {
            guard call.string("host") == nil, port == nil else {
                call.reply.fail(.invalidArgument, "A link already says where the server is: give no host or port with it.")
                return
            }
            run(call) { try $0.add(link: link, name: name, isCancelled: cancelled(call)) }
            return
        }
        guard let host = call.requiredString("host") else { return }
        if let key = call.string("key") {
            run(call) { try $0.add(host: host, port: port, key: key, name: name, isCancelled: cancelled(call, state: "saving")) }
        } else if let code = call.string("code") {
            run(call) { try $0.add(host: host, port: port, code: code, name: name, serverID: serverID, isCancelled: cancelled(call)) }
        }
    }

    /// `{server, code | key}`, and `confirm`.
    private static func pairAgain(_ call: ControlCall) {
        guard call.consented(ControlConsent.commands["servers.pair_again"] ?? ""),
              let server = call.requiredString("server") else { return }
        switch (call.string("code"), call.string("key")) {
        case (let code?, nil):
            run(call) { try $0.pairAgain(server, code: code, isCancelled: cancelled(call)) }
        case (nil, let key?):
            run(call) { try $0.pairAgain(server, key: key, isCancelled: cancelled(call, state: "saving")) }
        default:
            call.reply.fail(.invalidArgument, "Give one of code or key.", hint: "voice-hub servers pair-again --help")
        }
    }

    /// `{server, name}`: "" goes back to the server's own name.
    private static func rename(_ call: ControlCall) {
        guard let server = call.requiredString("server") else { return }
        guard let name = call.string("name") else {
            call.reply.fail(.invalidArgument, "Missing name.")
            return
        }
        run(call) { try $0.rename(server, to: name) }
    }

    /// `{server, direction: "up" | "down"}`.
    private static func move(_ call: ControlCall) {
        guard let server = call.requiredString("server") else { return }
        let direction = call.string("direction")
        guard direction == "up" || direction == "down" else {
            call.reply.fail(.invalidArgument, "direction must be up or down.")
            return
        }
        run(call) { try $0.move(server, up: direction == "up") }
    }

    /// `{server, host}`.
    private static func address(_ call: ControlCall, add: Bool) {
        guard let server = call.requiredString("server"), let host = call.requiredString("host") else { return }
        run(call) { commands in
            if add { return try commands.addAddress(server, host: host) }
            return try commands.removeAddress(server, host: host)
        }
    }

    /// `{server, confirm}`.
    private static func remove(_ call: ControlCall) {
        guard call.consented(ControlConsent.commands["servers.remove"] ?? ""),
              let server = call.requiredString("server") else { return }
        run(call) { try $0.remove(server) }
    }

    /// `{server, confirm}`: destructive (the key is gone).
    private static func removeKey(_ call: ControlCall) {
        guard let server = call.requiredString("server"), call.confirmed() else { return }
        run(call) { try $0.removeKey(server) }
    }

    /// `{confirm}`: destructive (the unreadable list is replaced).
    private static func reset(_ call: ControlCall) {
        guard call.confirmed() else { return }
        run(call) { try $0.reset() }
    }

    // MARK: Running

    /// Runs `work` with the app's commands on `work`, and replies once.
    static func run(_ call: ControlCall, _ body: @escaping (SpeechServerCommands) throws -> JSONValue) {
        guard let commands = make() else {
            call.reply.fail(ControlServers.macOnly)
            return
        }
        work.async {
            do {
                call.reply.succeed(try body(commands))
            } catch let error as ControlError {
                call.reply.fail(error)
            } catch {
                call.reply.fail(.internalError, "The speech-server command failed.")
            }
        }
    }

    /// Pairing stops (before the code is sent, or before anything is saved)
    /// once the command that asked is gone: Ctrl-C, or a closed socket. A
    /// progress event finds out; a reply nobody reads finds nothing. Saving a
    /// key (`state: "saving"`) asks the same way: before the key is saved,
    /// after the Keychain returned and before the list is written.
    static func cancelled(_ call: ControlCall, state: String = "pairing") -> () -> Bool {
        { () -> Bool in
            call.reply.event("progress", ["state": .string(state)])
            return !call.reply.isConnected
        }
    }
}
