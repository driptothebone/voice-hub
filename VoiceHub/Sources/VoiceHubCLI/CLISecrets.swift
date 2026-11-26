import Foundation
import VoiceHubControl

// #101: commands that share a secret or grant control need --yes; secrets
// can go to a new private file instead of the terminal, and the API key for
// another device can come from a file or stdin. Also `voice-hub cli …`, the
// ~/.local/bin link (CommandLineToolLink).
extension CLISession {
    // MARK: Consent

    /// A command that shares a secret or grants control: `--yes`, or exit 6
    /// with "check with the user first". Never a terminal prompt: the person
    /// who agrees is the user, so an agent must ask them, not type yes itself.
    /// Called before anything is read, created or sent.
    func requireConsent(_ effect: String) throws {
        guard options.yes else { throw ControlConsent.refusal(effect) }
    }

    /// An API key is credential input and needs consent like any secret
    /// (#101). One given on the command line (`--api-key`, `--token`,
    /// `--api-key-file` with a file or stdin) is refused before it is read
    /// and before any transport is used (`CLIRunner.run`). One from the
    /// environment (VOICEHUB_API_KEY, VOICEHUB_TOKEN) is refused when an HTTP
    /// request would carry it, before that request is made
    /// (`HTTPAPIChannel.call`); commands that stay on the control channel
    /// never send it.
    static let apiKeyInputEffect = "It reads an API key you gave it (--api-key, --token or --api-key-file) and uses it with an HTTP API."
    static let apiKeySendEffect = "It sends an API key (from VOICEHUB_API_KEY or VOICEHUB_TOKEN) to an HTTP API."

    /// `settings.set` arguments; a value that opens access needs consent and
    /// carries `confirm: true` (the app checks it again).
    func settingArguments(_ key: String, _ value: String) throws -> JSONValue {
        var args: [String: JSONValue] = ["key": .string(key), "value": .string(value)]
        if let effect = ControlConsent.settingEffect(key: key, value: .string(value)) {
            try requireConsent(effect)
            args["confirm"] = true
        }
        return .object(args)
    }

    // MARK: Secrets to a file

    /// Runs `work`, which hands out a secret, with `path` made first (new,
    /// mode 600), so a file that cannot be made stops the command before
    /// anything is sent. `work` returns its result and the bytes for the
    /// file. The file stays bound to the descriptor that made it until the
    /// bytes are written: they go through that descriptor, and when anything
    /// fails the cleanup removes the path only if it still names that file,
    /// so a file someone put there meanwhile is never written, emptied or
    /// removed. If the app answers but the file cannot be written, the error
    /// says what was lost (`lost`); the secret is never printed instead.
    func handOut(to path: String, lost: String, _ work: () throws -> (JSONValue, Data)) throws -> JSONValue {
        let output: CLIPrivateOutput
        do {
            output = try system.createPrivateOutput(path)
        } catch {
            throw ControlError(.invalidArgument, "Cannot create \(path): \(Self.fileError(error)). --to-file needs a new file; nothing was done.",
                               hint: "Pick a file name that does not exist yet, in a folder you can write.")
        }
        let result: JSONValue
        let data: Data
        do {
            (result, data) = try work()
        } catch {
            output.discard()
            throw error
        }
        do {
            try output.write(data)
        } catch {
            output.discard()
            throw ControlError(.failed, "Could not write \(path): \(Self.fileError(error)).", hint: lost)
        }
        output.close()
        return result
    }

    /// `result` without the secret fields, plus where they went.
    static func withoutSecrets(_ result: JSONValue, _ keys: [String], file: String?) -> JSONValue {
        var object = result.objectValue ?? [:]
        for key in keys { object[key] = nil }
        if let file { object["secret_file"] = .string(file) }
        return .object(object)
    }

    static func fileError(_ error: Error) -> String {
        if let error = error as? ControlError { return error.message }
        return (error as NSError).localizedDescription
    }

    // MARK: cli status|install|remove

    func commandLineTool(_ command: CLICommand) throws -> CLIOutcome {
        guard linksCommandLineTool else {
            let text = "On Linux the voice-hub command is installed with the server (linux/install.sh); there is no app to link, so nothing changes here."
            guard command == .cliStatus else { throw ControlError(.unavailable, text) }
            return CLIOutcome(result: ["state": "not_applicable", "platform": "linux"], stdout: text)
        }
        let tool = system.executablePath.flatMap(CommandLineToolLink.bundledTool(executable:))
        let link = CommandLineToolLink(home: system.homeDirectory, toolPath: tool)
        var action = "status"
        do {
            switch command {
            case .cliInstall:
                try link.install()
                action = "install"
            case .cliRemove:
                try link.remove()
                action = "remove"
            default:
                break
            }
        } catch let failure as CommandLineToolLink.Failure {
            switch failure.kind {
            case .noTool:
                throw ControlError(.unavailable, failure.message,
                                   hint: "Run the voice-hub inside the app: \"/Applications/Voice Hub.app/Contents/MacOS/voice-hub\" cli install")
            case .foreign:
                throw ControlError(.failed, failure.message, hint: "See it with: ls -l \(CommandLineToolLink.displayPath)")
            case .failed:
                throw ControlError(.failed, failure.message)
            }
        }
        let report = link.report(state: link.state(), onPath: link.isOnPath(environment["PATH"]))
        return CLIOutcome(result: report, stdout: CLIRender.commandLineTool(report, action: action))
    }

    // MARK: API key from a file

    /// `--api-key-file FILE|-`: the first line of a file (at most 4 KiB) or
    /// of stdin. Errors never contain what was read.
    static func readAPIKey(_ source: String, system: CLISystem, console: CLIConsole) throws -> String {
        let text: String
        if source == "-" {
            text = console.readLine() ?? ""
        } else {
            if let size = system.fileSize(source), size > 4096 {
                throw ControlError(.invalidArgument, "--api-key-file \(source) is larger than 4 KiB; it should hold one key.")
            }
            do {
                text = String(decoding: try system.readFile(source), as: UTF8.self)
            } catch {
                throw ControlError(.invalidArgument, "Cannot read --api-key-file \(source). Check that it exists and is readable.")
            }
        }
        let key = (text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "")
            .trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else {
            throw ControlError(.invalidArgument, source == "-" ? "No API key on stdin." : "--api-key-file \(source) holds no key.")
        }
        return key
    }
}
