import Dispatch
import Foundation
import VoiceHubControl

/// What a speech server offers right now (issue #80), for `/server/info`.
/// Only engines a request could use count: switched on with their model and
/// runtime installed (the same test as `/health`'s engine booleans). A server
/// without models reports `stt: []` and counts of 0, never an absent field.
struct ServerOffers: Equatable {
    var stt: [String]
    var kokoroVoices: Int
    var piperVoices: Int

    static let none = ServerOffers(stt: [], kokoroVoices: 0, piperVoices: 0)

    /// File reads only; any thread.
    static func current() -> ServerOffers {
        let callable = ModelCatalog.callableEngines(enabled: ModelEnabledState.load())
        return ServerOffers(
            stt: callable["whisper"] == true ? ModelCatalog.availableWhisperModels().map(\.rawValue) : [],
            kokoroVoices: callable["kokoro"] == true ? KokoroVoiceCatalog.available.count : 0,
            piperVoices: callable["piper"] == true ? Services.availablePiperVoices().count : 0)
    }

    var json: JSONValue {
        ["stt": .array(stt.map(JSONValue.string)),
         "tts": ["kokoro": .int(kokoroVoices), "piper": .int(piperVoices)]]
    }
}

extension VoiceAppState {
    /// `GET /server/info` (issue #80). The listener already decided the
    /// caller: any active key with either scope (`401`/`403` otherwise), or
    /// this machine's keyless loopback caller where no key is required
    /// (`key` is then `null`).
    ///
    /// Runs on the listener's accept queue, which must never wait: the
    /// MagicDNS lookup (a subprocess, cached) and the model scan run on a
    /// utility queue, then the network state is read on the main queue,
    /// where it lives, and the answer goes back from there.
    func handleServerInfo(_ req: VoiceModelsServer.Request,
                          respond: @escaping (VoiceModelsServer.Response) -> Void) {
        let caller = req.caller
        DispatchQueue.global(qos: .utility).async {
            let dnsName = TailscaleDNSName.shared.current()
            let offers = ServerOffers.current()
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    respond(.json(["error": "server unavailable"], status: 503))
                    return
                }
                let info = Self.serverInfoJSON(self.networkStatusInput(tailscaleDNSName: dnsName),
                                               offers: offers, caller: caller)
                respond(VoiceModelsServer.Response(status: 200, contentType: "application/json",
                                                   body: info.encoded()))
            }
        }
    }
}
