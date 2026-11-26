import Foundation
import VoiceHubControl

/// One request to Voice Hub's HTTP API routes, sent either through the
/// control channel's `api` passthrough (this Mac, no key, API switch not
/// needed) or over real HTTP (another device, or the local fallback).
struct APICall {
    var method: String
    var path: String
    var query: [String: String] = [:]
    var headers: [String: String] = [:]
    var body: Data?
    var timeout: TimeInterval = 60
}

protocol APIChannel {
    func call(_ call: APICall) throws -> HTTPReply
}

/// The control channel's `api` command: same routes, no TCP.
struct ControlAPIChannel: APIChannel {
    /// Sends one control command (cmd, args, body, timeout).
    let send: (String, JSONValue, Data?, TimeInterval?) throws -> ControlReply

    func call(_ call: APICall) throws -> HTTPReply {
        var headers: [String: JSONValue] = [:]
        for (name, value) in call.headers { headers[name.lowercased()] = .string(value) }
        let args: JSONValue = ["method": .string(call.method), "path": .string(call.path),
                               "query": .object(call.query.mapValues(JSONValue.string)), "headers": .object(headers)]
        let reply = try send("api", args, call.body, call.timeout)
        guard let status = reply.result["status"]?.intValue else {
            throw ControlError(.protocolError, "Voice Hub sent an API answer without a status.")
        }
        return HTTPReply(status: status, contentType: reply.result["content_type"]?.stringValue, body: reply.body)
    }
}

struct HTTPAPIChannel: APIChannel {
    let host: String
    let port: Int
    let apiKey: String?
    let transport: CLITransport
    /// A key is set but `--yes` was not given (#101): nothing is sent.
    var keyNeedsConsent = false

    var address: String { host.contains(":") && !host.hasPrefix("[") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    func call(_ call: APICall) throws -> HTTPReply {
        if keyNeedsConsent, let apiKey, !apiKey.isEmpty { throw ControlConsent.refusal(CLISession.apiKeySendEffect) }
        let request = CLIRequest.make(baseURL: try CLIRequest.baseURL(host: host, port: port), path: call.path,
                                      query: call.query, method: call.method, headers: call.headers,
                                      body: call.body, apiKey: apiKey, timeout: call.timeout)
        do {
            return try transport.send(request)
        } catch let error as ControlError where error.code == .notRunning {
            throw ControlError(.notRunning, "Nothing answered at \(address).", hint: error.hint)
        }
    }
}

/// The use commands, written once for both channels.
struct VoiceHubAPI {
    let channel: APIChannel
    let system: CLISystem

    static let maximumAudioBytes = 512 * 1024 * 1024
    static let pollInterval: TimeInterval = 2
    /// Job polls that may time out in a row before the command gives up (the
    /// job itself keeps running in the app).
    static let pollTimeoutRetries = 3

    func checked(_ call: APICall, modelRequested: Bool = true) throws -> HTTPReply {
        let reply = try channel.call(call)
        guard (200...299).contains(reply.status) else {
            throw CLIHTTPErrors.map(status: reply.status, body: reply.body, modelRequested: modelRequested)
        }
        return reply
    }

    func json(_ call: APICall, modelRequested: Bool = true) throws -> JSONValue {
        let reply = try checked(call, modelRequested: modelRequested)
        guard let value = try? JSONValue.decode(reply.body), value.objectValue != nil else {
            throw ControlError(.protocolError, "Voice Hub sent an unexpected answer to \(call.path).")
        }
        return value
    }

    /// `GET /health`, in the same shape as the control `status` engines so
    /// scripts read one format. `via: "http"` says it came from the API.
    func health() throws -> JSONValue {
        let health = try json(APICall(method: "GET", path: "/health", timeout: 15))
        guard health["status"]?.stringValue == "ok" else {
            throw ControlError(.protocolError, "Voice Hub sent an invalid health answer.")
        }
        var engines: [String: JSONValue] = [:]
        for name in ["whisper", "kokoro", "piper"] {
            engines[name] = ["enabled": health["enabled"]?[name] ?? .null, "ready": health[name] ?? .null]
        }
        return ["app": ["version": health["version"] ?? .null, "build": health["build"] ?? .null],
                "engines": .object(engines), "via": "http"]
    }

    /// Kokoro: `GET /voices` as is. Piper: the `piper:` entries of
    /// `GET /v1/audio/voices`.
    func voices(engine: String) throws -> JSONValue {
        if engine == "piper" {
            let list = try json(APICall(method: "GET", path: "/v1/audio/voices", timeout: 15))
            let ids = (list["voices"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue }
                .filter { $0.hasPrefix("piper:") }.map { String($0.dropFirst("piper:".count)) }
            return ["engine": "piper", "count": .int(ids.count),
                    "voices": .array(ids.map { ["id": .string($0), "name": .string($0)] })]
        }
        return try json(APICall(method: "GET", path: "/voices", timeout: 15))
    }

    /// Always an async job: `POST /stt?async=1` answers at once with a job id,
    /// then `GET /jobs/<id>` is polled every 2 seconds for as long as the job
    /// is queued or running. A long queue or a long recording therefore never
    /// trips a receive timeout, and the job id is known (and printed) before
    /// any wait, so an interrupted run can be picked up with `--job`.
    func transcribe(audio: Data, language: String?, model: String?, progress: ProgressPrinter) throws -> JSONValue {
        var query: [String: String] = ["async": "1"]
        if let model { query["model"] = model }
        if let language { query["language"] = language }
        let headers = ["Content-Type": "application/octet-stream", "Accept": "application/json"]
        progress.state("Sending \(ByteFormat.string(audio.count)) of audio…",
                       ["state": "uploading", "bytes": .int(audio.count)])
        let submitted = try json(APICall(method: "POST", path: "/stt", query: query, headers: headers,
                                         body: audio, timeout: 600), modelRequested: model != nil)
        guard let id = submitted["id"]?.stringValue, !id.isEmpty else {
            throw ControlError(.protocolError, "Voice Hub sent an invalid job id.")
        }
        progress.state("Transcription job \(id) accepted.",
                       ["job_id": .string(id), "state": submitted["state"] ?? "queued"])
        return try waitForTranscription(id, progress: progress)
    }

    /// Polls a transcription job until it is done or failed. There is no
    /// overall time limit: the app ends every job (and its own work has a
    /// deadline), and Ctrl-C leaves the job running with its id on screen.
    func waitForTranscription(_ id: String, progress: ProgressPrinter) throws -> JSONValue {
        var timeouts = 0
        while true {
            let job: JSONValue
            do {
                job = try json(APICall(method: "GET", path: "/jobs/\(id)", timeout: 30))
                timeouts = 0
            } catch let error as ControlError where error.code == .timeout && timeouts < Self.pollTimeoutRetries {
                timeouts += 1
                system.sleep(Self.pollInterval)
                continue
            } catch {
                throw Self.lostJob(error, id: id)
            }
            if let kind = job["kind"]?.stringValue, kind != "stt" {
                throw ControlError(.invalidArgument, "Job \(id) is not a transcription (it is a \(kind) job).",
                                   details: ["job_id": .string(id)])
            }
            guard let state = job["state"]?.stringValue else {
                throw ControlError(.protocolError, "Voice Hub sent an invalid status for transcription job \(id).",
                                   details: ["job_id": .string(id)])
            }
            switch state {
            case "done":
                guard let text = job["text"]?.stringValue else {
                    throw ControlError(.protocolError, "Voice Hub sent no text for transcription job \(id).",
                                       details: ["job_id": .string(id)])
                }
                return ["text": .string(text), "job_id": .string(id)]
            case "failed":
                throw ControlError(.failed, "Transcription job \(id) failed: \(job["error"]?.stringValue ?? "unknown reason").",
                                   details: ["job_id": .string(id)])
            case "queued", "running":
                var data: [String: JSONValue] = ["job_id": .string(id), "state": .string(state)]
                if let position = job["queue_position"] { data["queue_position"] = position }
                let place = job["queue_position"]?.intValue.map { " (number \($0) in the queue)" } ?? ""
                progress.state("Transcription \(state)\(place)…", .object(data))
            default:
                throw ControlError(.protocolError, "Voice Hub reported an unknown state for transcription job \(id): \(state).",
                                   details: ["job_id": .string(id)])
            }
            system.sleep(Self.pollInterval)
        }
    }

    /// A poll that failed: the job may still be running in the app, so the
    /// error names it and says how to pick it up again.
    static func lostJob(_ error: Error, id: String) -> ControlError {
        let failure = (error as? ControlError) ?? ControlError(.internalError, "Unexpected error: \(error.localizedDescription)")
        var details = failure.details?.objectValue ?? [:]
        details["job_id"] = .string(id)
        switch failure.code {
        case .notFound:
            return ControlError(.notFound, "Voice Hub has no transcription job \(id). It keeps a finished result for 5 minutes and forgets its jobs when it quits.",
                                hint: "Transcribe the file again.", details: .object(details))
        case .notRunning:
            // Also reached by `transcribe --job` when Voice Hub is not running at all.
            return ControlError(.notRunning, "Voice Hub is not answering, so transcription job \(id) could not be checked.",
                                hint: "If Voice Hub is still running, try again: voice-hub transcribe --job \(id). A job does not survive Voice Hub quitting.",
                                details: .object(details))
        default:
            break
        }
        return ControlError(failure.code, "\(failure.message) Transcription job \(id) may still finish in Voice Hub.",
                            hint: "Get the text later with: voice-hub transcribe --job \(id) (Voice Hub keeps a finished result for 5 minutes).",
                            details: .object(details))
    }

    /// `POST /tts` → WAV bytes. Kokoro unless the voice is `piper:<voice>`.
    func synthesize(text: String, voice: String?) throws -> Data {
        var payload: [String: JSONValue] = ["text": .string(text), "engine": "kokoro"]
        if let voice {
            if voice.lowercased().hasPrefix("piper:") {
                payload["engine"] = "piper"
                payload["voice"] = .string(String(voice.dropFirst("piper:".count)))
            } else {
                payload["voice"] = .string(voice)
            }
        }
        let reply = try checked(APICall(method: "POST", path: "/tts",
                                        headers: ["Content-Type": "application/json", "Accept": "audio/wav"],
                                        body: JSONValue.object(payload).encoded(), timeout: 600))
        guard Self.isWAV(reply.body) else { throw ControlError(.protocolError, "Voice Hub did not send WAV audio.") }
        return reply.body
    }

    static func isWAV(_ data: Data) -> Bool {
        data.count >= 12 && data.prefix(4) == Data("RIFF".utf8) && data.dropFirst(8).prefix(4) == Data("WAVE".utf8)
    }
}
