import Foundation
import VoiceHubControl

/// models.list, models.install, models.verify, models.remove, models.enable,
/// models.cancel (spec §3 WP-C). Arguments are checked here, before touching the app state;
/// the work itself runs in `VoiceAppState+Models.swift`, so Settings and the
/// command line share one install at a time.
enum ModelsControlCommands {
    static let handlers: [String: ControlCommandHandler] = [
        "models.list": list,
        "models.install": install,
        "models.verify": verify,
        "models.remove": remove,
        "models.enable": enable,
        "models.cancel": cancel,
    ]

    /// Stops the download, repair or check in progress (Settings' Cancel
    /// button). `{model, cancelled: true}`; nothing running → `not_found`.
    static func cancel(_ call: ControlCall) {
        call.onMain { state in
            guard let task = state.modelTask else {
                call.reply.fail(.notFound, "No model download or check is running.",
                                hint: "See the models with: voice-hub models list")
                return
            }
            state.cancelModelTask()
            call.reply.succeed(["model": .string(task.model), "operation": .string(task.operation.rawValue),
                                "cancelled": true])
        }
    }

    static func list(_ call: ControlCall) {
        call.onMain { state in call.reply.succeed(state.modelsJSON()) }
    }

    /// `{model, mode: "download"|"repair"}` → progress events, then
    /// `{model, outcome}`. The install belongs to the app: it continues (and
    /// Settings shows it) if the caller disconnects.
    static func install(_ call: ControlCall) {
        guard let id = modelArgument(call) else { return }
        let mode = call.string("mode") ?? "download"
        guard let operation = ModelTaskStatus.Operation(rawValue: mode), operation != .verify else {
            call.reply.fail(.invalidArgument, "Unknown mode \(mode). Use download or repair.",
                            details: ["allowed": ["download", "repair"]])
            return
        }
        start(call, id: id, operation: operation)
    }

    /// `{model}` → progress events while hashing, then `{model, verified, sha256}`.
    static func verify(_ call: ControlCall) {
        guard let id = modelArgument(call) else { return }
        start(call, id: id, operation: .verify)
    }

    /// `{model, confirm: true}` → `{model, removed, freed_bytes, selection}`.
    static func remove(_ call: ControlCall) {
        guard let id = modelArgument(call), call.confirmed() else { return }
        call.onMain { state in
            switch state.removeModel(id) {
            case .success(let result): call.reply.succeed(result)
            case .failure(let error): call.reply.fail(error)
            }
        }
    }

    /// `{engine: "whisper"|"kokoro"|"piper", enabled: Bool}` → `{engine, enabled}`.
    static func enable(_ call: ControlCall) {
        guard let engine = call.requiredString("engine") else { return }
        guard let enabled = call.bool("enabled") else {
            call.reply.fail(.invalidArgument, "Missing enabled (true or false).")
            return
        }
        call.onMain { state in
            do { call.reply.succeed(try state.setEngineEnabled(engine, enabled: enabled)) }
            catch let error as ControlError { call.reply.fail(error) }
            catch { call.reply.fail(.internalError, error.localizedDescription) }
        }
    }

    // MARK: - Helpers

    /// The `model` argument: a known model id, or the name of an installed
    /// Whisper model added by hand. Replies and returns nil when unusable.
    private static func modelArgument(_ call: ControlCall) -> String? {
        guard let raw = call.requiredString("model") else { return nil }
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let model = ManagedModel.model(id) { return model.id }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        guard id.count <= 64, id.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              ModelCatalog.resolveWhisperModel(id) != nil else {
            call.reply.fail(VoiceAppState.unknownModel(raw))
            return nil
        }
        return id
    }

    /// Runs a download, repair or verify, forwarding progress as events. Events
    /// and the result go out in order on a private queue, so a slow reader never
    /// holds up the main thread.
    private static func start(_ call: ControlCall, id: String, operation: ModelTaskStatus.Operation) {
        let reply = call.reply
        let relay = DispatchQueue(label: "com.driptothebone.voicehub.control.models")
        call.onMain { state in
            let refused = state.startModelTask(id, operation: operation, onProgress: { task in
                let data = task.progressJSON
                relay.async { reply.event("progress", data) }
            }, completion: { result in
                relay.async {
                    switch result {
                    case .success(let value): reply.succeed(value)
                    case .failure(let error): reply.fail(error)
                    }
                }
            })
            if let refused { relay.async { reply.fail(refused) } }
        }
    }
}
