import Foundation

/// OpenAI wire adapter. Never interprets uploaded binary audio as text.
enum OpenAIAudio {
    static let aliases: Set<String> = ["alloy", "echo", "fable", "onyx", "nova", "shimmer", "ash", "coral", "sage"]

    static func voice(_ requested: String, defaultVoice: String = KokoroVoiceCatalog.defaultName) -> String {
        aliases.contains(requested.lowercased()) ? defaultVoice : requested
    }

    /// Open WebUI consumes `{"voices": [{"id": ..., "name": ...}]}`.
    /// Prefix Piper IDs so model=tts-1 can route them without a separate picker.
    static func voices(kokoro: [KokoroVoice], piper: [String]) -> [[String: String]] {
        kokoro.map { ["id": $0.id, "name": "\($0.name) (Kokoro)"] } +
        piper.map { ["id": "piper:\($0)", "name": "\($0) (Piper)"] }
    }

    static func error(_ message: String, status: Int, code: String = "invalid_request_error") -> VoiceModelsServer.Response {
        .json(["error": ["message": message,
                         "type": status == 503 ? "service_unavailable" : "invalid_request_error",
                         "code": code]], status: status)
    }

    /// The Whisper model a `/v1/audio/transcriptions` request runs on.
    /// A Voice Hub Whisper model name (an installed `ggml-<name>.bin`, or a
    /// whisper.cpp ggml name such as `large-v3` or `large-v3-turbo`) is used
    /// exactly as asked: when it is not installed, `/stt` answers 400 unknown
    /// model and Voice Hub never runs another model instead. OpenAI's own
    /// model names (`whisper-1`, `gpt-4o-transcribe`, …) mean "Voice Hub's
    /// model": `configured`, the one chosen in Settings.
    ///
    /// A pinned download's manifest id (`whisper-large-v3`,
    /// `whisper-large-v3-turbo`, also what some OpenAI-compatible services
    /// call these models) names that same model. ggml names are lower case,
    /// so `Large-V3` is `large-v3` and gets the pinned-size check.
    static func whisperModel(requested: String, installed: (String) -> Bool, configured: String) -> String {
        let name = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        if let asset = ModelAssets.all.first(where: {
            $0.installPath.hasPrefix("whisper/") && $0.id.caseInsensitiveCompare(name) == .orderedSame
        }) {
            return asset.modelID
        }
        if isWhisperModelName(name) { return name.lowercased() }
        return installed(name) ? name : configured
    }

    /// A pinned Voice Hub Whisper model, or a name in whisper.cpp's ggml
    /// naming: tiny, base, small, medium, large or large-v1…v3, optionally with
    /// `.en`, `-turbo` and a quantization suffix such as `-q5_0`.
    static func isWhisperModelName(_ name: String) -> Bool {
        if ModelAssets.whisperAsset(forModel: name) != nil { return true }
        let ggml = #"^(tiny|base|small|medium|large(-v[1-3])?)(\.en)?(-turbo)?(-q[0-9]+_[0-9a-z]+)?$"#
        return name.range(of: ggml, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// `/stt`'s 400 "unknown model" in OpenAI's shape, with OpenAI's
    /// `model_not_found` code and the installed models. Nil for any other answer.
    static func unknownModelError(_ response: VoiceModelsServer.Response) -> VoiceModelsServer.Response? {
        guard response.status == 400,
              let payload = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any],
              payload["error"] as? String == "unknown model" else { return nil }
        let model = payload["model"] as? String ?? ""
        let available = payload["available"] as? [String] ?? []
        let installed = available.isEmpty
            ? "No Whisper model is installed."
            : "Installed: \(available.joined(separator: ", "))."
        return error("unknown model: \(model) is not installed. \(installed)", status: 400, code: "model_not_found")
    }

    /// Strict CRLF framing; search delimiters in bytes so arbitrary audio (including NUL)
    /// survives intact. Reject duplicate fields and malformed/unfinished parts.
    static func multipart(_ body: Data, contentType: String) -> [String: Data]? {
        let segments = contentType.components(separatedBy: ";")
        guard segments.first?.trimmingCharacters(in: .whitespaces).lowercased() == "multipart/form-data",
              let parameter = segments.dropFirst().first(where: { $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("boundary=") }) else { return nil }
        var boundary = String(parameter.split(separator: "=", maxSplits: 1).last ?? "")
            .trimmingCharacters(in: .whitespaces)
        if boundary.hasPrefix("\""), boundary.hasSuffix("\"") { boundary = String(boundary.dropFirst().dropLast()) }
        guard !boundary.isEmpty, boundary.utf8.count <= 70,
              boundary.utf8.allSatisfy({ $0 >= 33 && $0 <= 126 && $0 != 34 }) else { return nil }
        let marker = Data("--\(boundary)".utf8)
        let separator = Data("\r\n--\(boundary)".utf8)
        let crlf = Data("\r\n".utf8)
        let headerEnd = Data("\r\n\r\n".utf8)
        guard body.starts(with: marker) else { return nil }
        var cursor = marker.count
        var fields: [String: Data] = [:]
        while cursor < body.count {
            if body[cursor...].starts(with: Data("--".utf8)) {
                cursor += 2
                if body[cursor...].starts(with: crlf) { cursor += 2 }
                return cursor == body.count ? fields : nil
            }
            guard body[cursor...].starts(with: crlf) else { return nil }
            cursor += 2
            guard let end = body.range(of: headerEnd, in: cursor..<body.count),
                  end.lowerBound - cursor <= 8192,
                  let headers = String(data: body[cursor..<end.lowerBound], encoding: .utf8),
                  let disposition = headers.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("content-disposition:") }),
                  disposition.lowercased().contains("form-data"),
                  let namePart = disposition.components(separatedBy: ";").first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("name=\"") }),
                  let name = namePart.split(separator: "\"", omittingEmptySubsequences: false).dropFirst().first.map(String.init),
                  ["file", "model", "language", "response_format"].contains(name), fields[name] == nil else { return nil }
            cursor = end.upperBound
            guard let next = body.range(of: separator, in: cursor..<body.count) else { return nil }
            fields[name] = Data(body[cursor..<next.lowerBound])
            cursor = next.lowerBound + 2 + marker.count
        }
        return nil
    }

    static func string(_ fields: [String: Data], _ key: String) -> String? {
        guard let data = fields[key], data.count <= 4096 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
