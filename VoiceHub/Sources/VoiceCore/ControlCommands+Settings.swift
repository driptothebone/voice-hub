import Foundation
import VoiceHubControl

/// Control commands for Settings (spec §3 WP-D): `settings.list`,
/// `settings.get`, `settings.set` and `audio.devices`. The registry does the
/// parsing and validation; these handlers only move it onto the main thread
/// and turn its answer into one reply.
enum SettingsControlCommands {
    static let handlers: [String: ControlCommandHandler] = {
        var table: [String: ControlCommandHandler] = [
            "settings.list": list,
            "settings.get": get,
            "settings.set": set,
        ]
        #if !os(Linux)
        // No audio devices on the headless Linux server.
        table["audio.devices"] = audioDevices
        #endif
        return table
    }()

    /// `{"settings":[SettingInfo]}`
    static func list(_ call: ControlCall) {
        call.onMain { state in
            call.reply.succeed(SettingsRegistry(backend: state).list())
        }
    }

    /// `{key}` → `{"setting":SettingInfo}`
    static func get(_ call: ControlCall) {
        guard let key = call.requiredString("key") else { return }
        call.onMain { state in
            run(call) { ["setting": try SettingsRegistry(backend: state).get(key)] }
        }
    }

    /// `{key, value}` → `{"setting":SettingInfo,"changed":Bool}`. `value` is
    /// the text the user typed ("on", "1.25", "cmd+shift+d") or plain JSON.
    static func set(_ call: ControlCall) {
        guard let key = call.requiredString("key") else { return }
        guard let value = call.args["value"] else {
            call.reply.fail(.invalidArgument, "Missing value.",
                            hint: "Give the new value, e.g. voice-hub settings set \(key) <value>")
            return
        }
        // #101: turning the API or a network on, or the local key off, grants
        // control; it needs the user's yes (`confirm`, the CLI's --yes).
        if let effect = ControlConsent.settingEffect(key: key, value: value), !call.consented(effect) { return }
        #if !os(Linux)
        // #103: the speech-server list's one owner writes the engine choice,
        // on a background thread (the main thread never waits for the
        // owner); the reply is read on the main thread afterwards. The route
        // follows the registry's own key for what was typed (any case, any
        // padding), never the spelling. A value that names no choice goes to
        // the registry, which refuses it without writing.
        if let engine = SettingsRegistry.speechEngineChange(key: key, value: value) {
            DispatchQueue.global(qos: .userInitiated).async {
                let changed: Bool
                // Off main: this background queue waits for the owner.
                do { changed = try SettingsRegistry.saveSpeechEngine(engine.location, value: value) } catch let error as ControlError {
                    call.reply.fail(error)
                    return
                } catch {
                    call.reply.fail(.failed, error.localizedDescription)
                    return
                }
                call.onMain { state in
                    run(call) { ["setting": try SettingsRegistry(backend: state).get(engine.key), "changed": .bool(changed)] }
                }
            }
            return
        }
        #endif
        call.onMain { state in
            run(call) { try SettingsRegistry(backend: state).set(key, to: value) }
        }
    }

    #if !os(Linux)
    /// `{"inputs":[AudioDevice],"outputs":[AudioDevice],"microphone":…,"speaker":…}`
    static func audioDevices(_ call: ControlCall) {
        call.onMain { state in
            call.reply.succeed(devicesJSON(state))
        }
    }

    /// AudioDevice = `{"uid","name","selected","default"}`. `selected` marks the
    /// device chosen in Settings → Audio Devices (none while it is automatic);
    /// `default` marks the Mac's own default device.
    static func devicesJSON(_ backend: SettingsBackend) -> JSONValue {
        func rows(input: Bool) -> JSONValue {
            let selected = input ? backend.inputDeviceUID : backend.outputDeviceUID
            let systemDefault = backend.settingsDefaultDeviceUID(input: input)
            return .array(backend.settingsDevices(input: input).map { device in
                ["uid": .string(device.uid), "name": .string(device.name),
                 "selected": .bool(device.uid == selected), "default": .bool(device.uid == systemDefault)]
            })
        }
        return [
            "inputs": rows(input: true),
            "outputs": rows(input: false),
            "microphone": .string(backend.inputDeviceUID.isEmpty ? "automatic" : backend.inputDeviceUID),
            "speaker": .string(backend.outputDeviceUID.isEmpty ? "system" : backend.outputDeviceUID),
        ]
    }
    #endif

    /// Replies with `work`'s result, or with the `ControlError` it threw.
    private static func run(_ call: ControlCall, _ work: () throws -> JSONValue) {
        do {
            call.reply.succeed(try work())
        } catch let error as ControlError {
            call.reply.fail(error)
        } catch {
            call.reply.fail(.failed, error.localizedDescription)
        }
    }
}
