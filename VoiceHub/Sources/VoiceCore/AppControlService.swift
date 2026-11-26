import Foundation
import VoiceHubControl

/// Owns the app's local control channel (vh-agent-cli spec §2): the Unix
/// socket the `voice-hub` command talks to. Started by VoiceAppDelegate after
/// launch, never by VoiceAppState (RenderCheck and tests build a VoiceAppState
/// and must not open a socket). A failure is logged and the app carries on
/// without the control channel.
final class AppControlService {
    /// While another instance still owns the socket (a relaunch overlaps the
    /// old instance quitting), try again this many times, a second apart.
    static let alreadyRunningRetries = 10

    private weak var appState: VoiceAppState?
    private var server: ControlServer?
    private var stopped = false

    init(appState: VoiceAppState) {
        self.appState = appState
    }

    /// `VOICEHUB_CONTROL_SOCKET` wins; else `<appSupport>/control/voicehub.sock`.
    static func socketPath(environment: [String: String], appSupportDir: String) -> String {
        if let override = environment["VOICEHUB_CONTROL_SOCKET"], !override.isEmpty { return override }
        return ControlEndpoint.socketPath(appSupportDir: appSupportDir)
    }

    /// Main thread.
    func start() {
        guard server == nil else { return }
        stopped = false
        let environment = ProcessInfo.processInfo.environment
        if environment["VOICEHUB_CONTROL_DISABLED"] == "1" {
            Self.log("control: off (VOICEHUB_CONTROL_DISABLED=1)")
            return
        }
        let path = Self.socketPath(environment: environment, appSupportDir: Paths.appSupportDir)
        guard ControlEndpoint.fits(path) else {
            Self.log("control: off; the socket path is longer than \(ControlEndpoint.maximumPathBytes) bytes: \(path)")
            return
        }
        let server = ControlServer(socketPath: path, log: Self.log) { [weak appState = self.appState] incoming, reply in
            AppControlRouter.dispatch(incoming, reply: reply, appState: appState)
        }
        attempt(server, retriesLeft: Self.alreadyRunningRetries)
    }

    private func attempt(_ server: ControlServer, retriesLeft: Int) {
        guard !stopped, self.server == nil else { return }
        do {
            try server.start()
            self.server = server
        } catch ControlServerError.alreadyRunning where retriesLeft > 0 {
            if retriesLeft == Self.alreadyRunningRetries {
                Self.log("control: another Voice Hub owns the socket; waiting for it to quit")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.attempt(server, retriesLeft: retriesLeft - 1)
            }
        } catch let error as ControlServerError {
            Self.log("control: off; \(error.description)")
        } catch {
            Self.log("control: off; \(error)")
        }
    }

    /// Main thread.
    func stop() {
        stopped = true
        server?.stop()
        server = nil
    }

    private static func log(_ message: String) {
        Diagnostics.log(message, to: Paths.diagnosticLog)
    }
}
