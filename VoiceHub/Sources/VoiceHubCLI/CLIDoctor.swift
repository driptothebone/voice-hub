import Foundation
import VoiceHubControl

extension CLISession {
    /// The app's own report (permissions are checked inside the app, since
    /// macOS grants them per app) plus a same-Mac HTTP check done exactly the
    /// way a keyless local client such as a Hermes voice script calls the API.
    /// Exit 7 only when an issue has severity "action" (a person must change
    /// something in macOS, such as a blocked microphone); the HTTP check only
    /// ever adds warnings, since a command or a setting fixes those. Else 0.
    func doctor(deep: Bool) throws -> CLIOutcome {
        let report = try call("doctor", timeout: 30).result
        var object = report.objectValue ?? [:]
        var issues = report["issues"]?.arrayValue ?? []
        let network = report["network"]
        if network?["api"]?["enabled"]?.boolValue == true {
            let channel = HTTPAPIChannel(host: "127.0.0.1", port: network?["port"]?.intValue ?? options.port,
                                         apiKey: nil, transport: http)
            let probe = DoctorProbe.run(channel: channel, deep: deep,
                                        requireKeyLocal: network?["require_key_local"]?.boolValue == true)
            object["probe"] = probe.result
            issues += probe.issues
        } else {
            object["probe"] = ["skipped": "api_off"]
        }
        object["issues"] = .array(issues)
        let result = JSONValue.object(object)
        let needsPerson = issues.contains { $0["severity"]?.stringValue == "action" }
        return CLIOutcome(result: result, stdout: CLIRender.doctor(result), exit: needsPerson ? .needsHuman : .ok)
    }
}

/// Client-side HTTP checks on 127.0.0.1 with no key: GET /health and
/// GET /voices; with --deep also POST /tts then POST /stt of that audio.
enum DoctorProbe {
    static let phrase = "Voice Hub check"

    static func run(channel: HTTPAPIChannel, deep: Bool, requireKeyLocal: Bool) -> (result: JSONValue, issues: [JSONValue]) {
        var probe: [String: JSONValue] = ["address": .string(channel.address)]
        var issues: [JSONValue] = []

        func attempt(_ name: String, _ call: APICall) -> HTTPReply? {
            do {
                let reply = try channel.call(call)
                probe[name] = ["status": .int(reply.status), "ok": .bool((200...299).contains(reply.status))]
                return reply
            } catch {
                probe[name] = ["status": .null, "ok": false]
                return nil
            }
        }

        func check(_ name: String, _ route: String, _ reply: HTTPReply?) -> Bool {
            if let reply, (200...299).contains(reply.status) { return true }
            if reply?.status == 401, requireKeyLocal {
                // One warning however many probes it refuses.
                guard !issues.contains(where: { $0["id"]?.stringValue == "api_require_key_local" }) else { return false }
                issues.append(issue("api_require_key_local", "warning",
                                    "Require a key from \(CLIPlatform.thisMachine) too is on, so \(CLIPlatform.sameMachine) clients without a key (for example Hermes voice scripts) are refused.",
                                    "To let them in without a key: voice-hub --yes network require-key off"))
            } else {
                let (message, action) = explain(route, reply, address: channel.address)
                issues.append(issue("api_probe_\(name)", "warning", message, action))
            }
            return false
        }

        let health = attempt("health", APICall(method: "GET", path: "/health", timeout: 10))
        guard check("health", "/health", health) else { return (.object(probe), issues) }
        _ = check("voices", "/voices", attempt("voices", APICall(method: "GET", path: "/voices", timeout: 10)))

        if deep {
            let body = JSONValue.object(["text": .string(phrase)]).encoded()
            let tts = attempt("tts", APICall(method: "POST", path: "/tts",
                                             headers: ["Content-Type": "application/json", "Accept": "audio/wav"],
                                             body: body, timeout: 120))
            if check("tts", "/tts", tts), let wav = tts?.body {
                if VoiceHubAPI.isWAV(wav) {
                    probe["tts"] = ["status": .int(tts?.status ?? 200), "ok": true, "bytes": .int(wav.count)]
                    let stt = attempt("stt", APICall(method: "POST", path: "/stt",
                                                     headers: ["Content-Type": "audio/wav", "Accept": "application/json"],
                                                     body: wav, timeout: 300))
                    if check("stt", "/stt", stt), let stt {
                        let text = (try? JSONValue.decode(stt.body))?["text"]?.stringValue
                        probe["stt"] = ["status": .int(stt.status), "ok": .bool(text != nil), "text": .optional(text)]
                        if text == nil {
                            issues.append(issue("api_probe_stt", "warning", "/stt answered without a transcript.",
                                                "Check the Whisper model: voice-hub models verify large-v3"))
                        }
                    }
                } else {
                    probe["tts"] = ["status": .int(tts?.status ?? 200), "ok": false]
                    issues.append(issue("api_probe_tts", "warning", "/tts did not return WAV audio.",
                                        "Check the Kokoro engine: voice-hub models list"))
                    probe["stt"] = ["skipped": "tts_failed"]
                }
            } else {
                probe["stt"] = ["skipped": "tts_failed"]
            }
        }
        return (.object(probe), issues)
    }

    static func issue(_ id: String, _ severity: String, _ message: String, _ action: String?) -> JSONValue {
        ["id": .string(id), "severity": .string(severity), "message": .string(message), "action": .optional(action)]
    }

    /// The problem and the exact next step for an HTTP check that failed.
    static func explain(_ route: String, _ reply: HTTPReply?, address: String) -> (String, String) {
        guard let reply else {
            return ("The local API did not answer \(route) at \(address).",
                    "Check the listener with: voice-hub network status (Settings → Local API Server in Voice Hub)")
        }
        let body = (try? JSONValue.decode(reply.body))?.objectValue ?? [:]
        let error = body["error"]?.stringValue
        switch reply.status {
        case 401:
            return ("The local API refused \(route) without a key, so \(CLIPlatform.sameMachine) clients such as Hermes voice scripts fail.",
                    "Turn off Require a key from \(CLIPlatform.thisMachine) too (voice-hub --yes network require-key off), or give those clients a key.")
        case 403:
            return ("The local API refused \(route) (HTTP 403).",
                    "Look at the refusal in the access log: voice-hub network access-log")
        case 400 where error == "unknown model":
            let model = body["model"]?.stringValue ?? "large-v3"
            let download = CLIHTTPErrors.isDownloadableWhisperModel(model) ? model.lowercased() : "large-v3"
            return ("\(route) could not use the selected Whisper model \(model): it is not downloaded.",
                    "Download it with: voice-hub models download \(download) (or choose an installed model: voice-hub models list)")
        case 503 where error == "server busy" || error == "job queue full":
            return ("\(route) answered 503: Voice Hub was busy with other requests.", "Run voice-hub doctor again in a moment.")
        case 503:
            if let error, error.hasSuffix(" disabled") {
                let engine = String(error.dropLast(" disabled".count))
                return ("\(route) answered 503: the \(engine) engine is turned off.",
                        "Turn it on with: voice-hub models enable \(engine)")
            }
            return ("\(route) answered 503: the engine is off or its model is missing.",
                    "Check: voice-hub models list, then voice-hub models enable <engine> or voice-hub models download <id>")
        default:
            return ("\(route) answered HTTP \(reply.status).", "Look at the access log: voice-hub network access-log")
        }
    }
}
