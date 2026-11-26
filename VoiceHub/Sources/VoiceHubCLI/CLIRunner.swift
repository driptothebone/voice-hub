import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import VoiceHubControl

/// The voice-hub command: parses the arguments, runs one command and
/// returns the exit code. Everything it touches is injected, so tests run it
/// against fakes (no socket, no network, no processes).
public final class CLIRunner {
    let environment: [String: String]
    let console: CLIConsole
    let system: CLISystem
    let http: CLITransport
    let makeControl: (String) -> ControlTransport
    /// Whether `voice-hub cli …` manages a `~/.local/bin` link (macOS); on
    /// Linux the command is installed with the server. Tests set it.
    public var linksCommandLineTool = CLIPlatform.linksCommandLineTool
    /// Whether `voice-hub servers …` has a list to manage (macOS, #103). Tests set it.
    public var managesSpeechServers = CLIPlatform.managesSpeechServers

    /// `makeControl` builds the control-channel client for a socket path.
    public init(environment: [String: String], console: CLIConsole, system: CLISystem,
                http: CLITransport, makeControl: @escaping (String) -> ControlTransport) {
        self.environment = environment
        self.console = console
        self.system = system
        self.http = http
        self.makeControl = makeControl
    }

    public static func live() -> CLIRunner {
        CLIRunner(environment: ProcessInfo.processInfo.environment, console: StandardConsole(), system: LiveSystem(),
                  http: URLSessionTransport(), makeControl: { ControlClient(socketPath: $0) })
    }

    public func run(_ arguments: [String]) -> Int32 {
        var invocation: CLIInvocation
        do {
            invocation = try CLIParser.parse(arguments, environment: environment)
            // #101: a key given on the command line is credential input like
            // any secret: --yes first, before a file or stdin is read and
            // before any transport is used (help and version use none).
            if invocation.options.apiKeyIsExplicit, !invocation.options.yes, invocation.command.usesTransport {
                throw ControlConsent.refusal(CLISession.apiKeyInputEffect)
            }
            if let source = invocation.options.apiKeyFile, invocation.command.usesTransport {
                invocation.options.apiKey = try CLISession.readAPIKey(source, system: system, console: console)
            }
        } catch {
            return report(error, json: CLIParser.wantsJSON(arguments))
        }
        let session = CLISession(runner: self, options: invocation.options)
        do {
            let outcome = try session.execute(invocation.command, name: invocation.name)
            session.progress.endLine()
            if invocation.options.json {
                console.writeOut(CLIJSON.success(outcome.result) + "\n")
            } else {
                if !outcome.stdout.isEmpty { console.writeOut(Self.line(outcome.stdout)) }
                if !outcome.stderr.isEmpty { console.writeErr(Self.line(outcome.stderr)) }
            }
            return outcome.exit.rawValue
        } catch {
            session.progress.endLine()
            return report(error, json: invocation.options.json)
        }
    }

    /// Prints the error (JSON on stdout, or text on stderr) and returns its exit code.
    func report(_ error: Error, json: Bool) -> Int32 {
        let failure = (error as? ControlError) ?? ControlError(.internalError, "Unexpected error: \(error.localizedDescription)")
        if json {
            console.writeOut(CLIJSON.failure(failure) + "\n")
        } else {
            var text = "voice-hub: \(failure.message)\n"
            if let hint = failure.hint { text += "Hint: \(hint)\n" }
            console.writeErr(text)
        }
        return failure.code.exitCode.rawValue
    }

    static func line(_ text: String) -> String { text.hasSuffix("\n") ? text : text + "\n" }
}

/// State for one run: options, the control client, and the helpers that pick
/// a transport (control channel, local HTTP fallback, or another device).
final class CLISession {
    let options: CLIGlobalOptions
    let environment: [String: String]
    let console: CLIConsole
    let system: CLISystem
    let http: CLITransport
    let progress: ProgressPrinter
    let enclosing: EnclosingApp?
    /// The bundle id of the app this command works with: the app in
    /// VOICEHUB_APP_PATH when its Info.plist can be read, else the app that
    /// contains this command. It picks the control socket's folder and the
    /// default HTTP fallback port, the same way the app picks its own.
    let targetBundleIdentifier: String?
    let socketPath: String
    let control: ControlTransport
    let linksCommandLineTool: Bool
    let managesSpeechServers: Bool
    private var launchAttempted = false
    /// The control channel answered at least once during this command. After
    /// that, "not running" means the app went away mid-command, and the
    /// command must not start over against the HTTP API (another app may
    /// answer there, and the work already sent would be sent twice).
    private(set) var controlAnswered = false

    init(runner: CLIRunner, options: CLIGlobalOptions) {
        environment = runner.environment
        console = runner.console
        system = runner.system
        http = runner.http
        linksCommandLineTool = runner.linksCommandLineTool
        managesSpeechServers = runner.managesSpeechServers
        progress = ProgressPrinter(console: runner.console, json: options.json)
        let enclosing = EnclosingApp.find(system: runner.system)
        self.enclosing = enclosing
        var targetBundleIdentifier = enclosing?.bundleIdentifier
        if case .path(let path) = AppLauncher.target(environment: runner.environment, enclosing: enclosing),
           path != enclosing?.path, let identifier = EnclosingApp.bundleIdentifier(appPath: path, system: runner.system) {
            targetBundleIdentifier = identifier
        }
        self.targetBundleIdentifier = targetBundleIdentifier
        var resolved = options
        if !resolved.portIsExplicit && !resolved.isRemote {
            resolved.port = CLIDefaults.serverPort(bundleIdentifier: targetBundleIdentifier)
        }
        self.options = resolved
        socketPath = ControlEndpoint.socketPath(environment: runner.environment,
                                                bundleIdentifier: targetBundleIdentifier,
                                                homeDirectory: runner.system.homeDirectory)
        control = runner.makeControl(socketPath)
    }

    var timeZone: TimeZone { system.timeZone }

    // MARK: Control channel

    /// One control command. When the app is not running: with --launch it is
    /// started once and the command retried; otherwise `.notRunning`.
    func call(_ cmd: String, _ args: JSONValue = [:], body: Data? = nil, timeout: TimeInterval? = 30,
              onEvent: (ControlEvent) -> Void = { _ in }) throws -> ControlReply {
        do {
            return try rawCall(cmd, args, body: body, timeout: timeout, onEvent: onEvent)
        } catch let error as ControlError where error.code == .notRunning {
            guard options.launch, !launchAttempted else {
                throw ControlError(.notRunning, error.message,
                                   hint: "Start it with: voice-hub app launch (or add --launch to this command).")
            }
            try launchApp()
            return try rawCall(cmd, args, body: body, timeout: timeout, onEvent: onEvent)
        }
    }

    /// One control command, no launching.
    func rawCall(_ cmd: String, _ args: JSONValue = [:], body: Data? = nil, timeout: TimeInterval? = 30,
                 onEvent: (ControlEvent) -> Void = { _ in }) throws -> ControlReply {
        let request = ControlRequest(cmd: cmd, args: args, bodyBytes: body?.count ?? 0)
        do {
            let reply = try control.send(request, body: body, timeout: timeout, onEvent: onEvent)
            controlAnswered = true
            return reply
        } catch let error as ControlError {
            throw error
        } catch {
            throw ControlError(.internalError, "Control channel error: \(error.localizedDescription)")
        }
    }

    // MARK: Transport selection

    var httpChannel: HTTPAPIChannel {
        HTTPAPIChannel(host: options.httpHost, port: options.port, apiKey: options.apiKey, transport: http,
                       keyNeedsConsent: !options.yes)
    }

    /// The HTTP API for a use command. A key (from the environment; one on
    /// the command line was refused earlier) is sent only with `--yes`: the
    /// refusal (exit 6) comes before any request or progress line (#101).
    func httpAPI() throws -> VoiceHubAPI {
        if let key = options.apiKey, !key.isEmpty { try requireConsent(Self.apiKeySendEffect) }
        return VoiceHubAPI(channel: httpChannel, system: system)
    }

    var controlAPI: VoiceHubAPI {
        VoiceHubAPI(channel: ControlAPIChannel(send: { [unowned self] cmd, args, body, timeout in
            try self.call(cmd, args, body: body, timeout: timeout)
        }), system: system)
    }

    /// Use commands on this Mac: the control channel first; when it is not
    /// reachable (and --launch was not given), the HTTP API on 127.0.0.1.
    /// With --host another device: HTTP only. Once the control channel has
    /// answered, a later "not running" is reported as it is, never retried
    /// over HTTP.
    func localFirst<T>(control: () throws -> T, http: (VoiceHubAPI) throws -> T) throws -> T {
        if options.isRemote { return try http(try httpAPI()) }
        do {
            return try control()
        } catch let error as ControlError where error.code == .notRunning && !options.launch && !controlAnswered {
            do {
                return try http(try httpAPI())
            } catch let httpError as ControlError where httpError.code == .notRunning && httpError.details?["job_id"] == nil {
                // (An error about a job that was already sent keeps its own message and job id.)
                throw ControlError(.notRunning,
                                   "Voice Hub is not running: its control channel is not reachable and nothing answered at \(httpChannel.address).",
                                   hint: "Start it with: voice-hub app launch")
            }
        }
    }

    /// The same, for API routes: `api` passthrough or HTTP.
    func withAPI<T>(_ body: (VoiceHubAPI) throws -> T) throws -> T {
        try localFirst(control: { try body(controlAPI) }, http: body)
    }

    // MARK: Confirmation

    /// Destructive commands: --yes, or "yes" typed at a terminal. With --json
    /// or without a terminal, exit 6 instead of asking.
    func confirm(_ warning: String) throws {
        if options.yes { return }
        guard !options.json, console.stdinIsTerminal else {
            throw ControlError(.confirmationRequired, "\(warning) Add --yes to confirm.",
                               hint: "Run the command again with --yes.")
        }
        console.writeErr("\(warning)\nType yes to continue: ")
        let answer = console.readLine()?.trimmingCharacters(in: .whitespaces).lowercased()
        guard answer == "yes" else {
            throw ControlError(.confirmationRequired, "Not confirmed; nothing was changed.",
                               hint: "Type yes, or add --yes.")
        }
    }

    // MARK: App lifecycle

    /// Starts the app unless it already answers, then waits up to 20 s for
    /// `app.info`. Returns the app info plus `launched`.
    @discardableResult
    func launchApp() throws -> JSONValue {
        launchAttempted = true
        let target = AppLauncher.target(environment: environment, enclosing: enclosing)
        do {
            let info = try rawCall("app.info", timeout: 5).result
            try checkSameApp(info, target: target)
            return Self.merge(info, ["launched": false])
        } catch let error as ControlError where error.code == .notRunning {
            // Not running: open it below.
        }
        if case .path(let path) = target, path != enclosing?.path, !system.fileExists(path) {
            throw ControlError(.invalidArgument, "There is no app at \(path).",
                               hint: "Set VOICEHUB_APP_PATH to the location of Voice Hub.app.")
        }
        progress.note("Starting Voice Hub…")
        let status: Int32
        do {
            status = try system.run("/usr/bin/open", AppLauncher.openArguments(target: target, environment: environment.merging(["VOICEHUB_BACKGROUND_LAUNCH": "1"]) { _, new in new }))
        } catch {
            throw ControlError(.failed, "Could not run /usr/bin/open: \(error.localizedDescription)")
        }
        guard status == 0 else {
            throw ControlError(.failed, "macOS could not open Voice Hub (open exited with status \(status)).",
                               hint: "Set VOICEHUB_APP_PATH to the location of Voice Hub.app, or open it from Applications.")
        }
        let deadline = system.now().addingTimeInterval(AppLauncher.launchTimeout)
        while true {
            do {
                let info = try rawCall("app.info", timeout: 2).result
                try checkSameApp(info, target: target)
                return Self.merge(info, ["launched": true])
            } catch let error as ControlError where [.notRunning, .timeout, .internalError].contains(error.code) {
                // Still starting.
            }
            guard system.now() < deadline else {
                throw ControlError(.notRunning, "Voice Hub did not answer within 20 seconds of being opened.",
                                   hint: "If macOS shows a prompt, a person must allow the app (System Settings → Privacy & Security → Open Anyway). Then run: voice-hub app info")
            }
            system.sleep(0.5)
        }
    }

    /// With VOICEHUB_APP_PATH, the app that answers must be that app: another
    /// copy that shares its control channel is reported, never taken for it.
    func checkSameApp(_ info: JSONValue, target: AppLauncher.Target) throws {
        guard case .path(let path) = target, path != enclosing?.path,
              let expected = targetBundleIdentifier,
              let running = info["bundle_id"]?.stringValue, running != expected else { return }
        throw ControlError(.failed, "Another Voice Hub (\(running)) answers on this control channel, not the app at \(path) (\(expected)).",
                           hint: "Give this copy its own folder with VOICEHUB_APP_SUPPORT_DIR, or quit the other copy if nothing uses it.")
    }

    /// `app.quit`, then waits up to 10 s for the control socket to go away.
    func quitApp() throws -> CLIOutcome {
        do {
            _ = try rawCall("app.quit", timeout: 5)
        } catch let error as ControlError where error.code == .notRunning {
            return CLIOutcome(result: ["running": false, "was_running": false], stdout: "Voice Hub is not running.")
        }
        let deadline = system.now().addingTimeInterval(AppLauncher.quitTimeout)
        var nextStatusCheck = system.now().addingTimeInterval(1)
        while system.fileExists(socketPath) {
            if system.now() >= nextStatusCheck {
                nextStatusCheck = system.now().addingTimeInterval(1)
                // The app gives up the quit when a recording starts in the
                // moment before it goes (quitting would lose it): say so now,
                // like the refusal app.quit sends while already recording.
                if let status = try? rawCall("status", timeout: 2).result,
                   status["dictation"]?["state"]?.stringValue == "recording" {
                    throw ControlError(.busy, "A dictation started recording, so Voice Hub did not quit. Quitting now would lose it.",
                                       hint: "Stop it first with voice-hub dictation stop (or discard it with voice-hub dictation cancel --yes), then quit.")
                }
            }
            if system.now() >= deadline {
                // A crashed app can leave its socket file behind: ask once more.
                do { _ = try rawCall("app.info", timeout: 2) }
                catch let error as ControlError where error.code == .notRunning { break }
                catch {}
                throw ControlError(.failed, "Voice Hub is still running 10 seconds after it was asked to quit.",
                                   hint: "Quit it from its menu bar icon, then run: voice-hub app info")
            }
            system.sleep(0.25)
        }
        return CLIOutcome(result: ["running": false, "was_running": true], stdout: "Voice Hub quit.")
    }

    static func merge(_ result: JSONValue, _ extra: [String: JSONValue]) -> JSONValue {
        var object = result.objectValue ?? [:]
        object.merge(extra) { _, new in new }
        return .object(object)
    }
}
