import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import VoiceHubControl

// The HTTP side of the voice-hub command: requests to a Voice Hub HTTP API
// (another device with --host, or 127.0.0.1 when the control channel is not
// reachable), and the mapping of HTTP failures to the documented exit codes.

/// One HTTP response from a Voice Hub API.
public struct HTTPReply: Equatable {
    public let status: Int
    public let contentType: String?
    public let body: Data

    public init(status: Int, contentType: String? = nil, body: Data = Data()) {
        self.status = status
        self.contentType = contentType
        self.body = body
    }
}

/// Sends one HTTP request and waits for the answer. Tests replace it.
/// Throws `ControlError` (`.notRunning` when nothing answers, `.timeout`).
public protocol CLITransport {
    func send(_ request: URLRequest) throws -> HTTPReply
}

public struct URLSessionTransport: CLITransport {
    public init() {}

    public func send(_ request: URLRequest) throws -> HTTPReply {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let box = ResultBox()
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { data, response, error in
            if let error {
                let code = (error as NSError).code
                box.result = .failure(code == NSURLErrorTimedOut
                    ? ControlError(.timeout, "Timed out waiting for Voice Hub.")
                    : ControlError(.notRunning, "Nothing answered."))
            } else if let http = response as? HTTPURLResponse {
                box.result = .success(HTTPReply(status: http.statusCode,
                                                contentType: http.value(forHTTPHeaderField: "Content-Type"),
                                                body: data ?? Data()))
            } else {
                box.result = .failure(ControlError(.protocolError, "Voice Hub sent an invalid HTTP response."))
            }
            done.signal()
        }.resume()
        done.wait()
        return try box.result?.get() ?? HTTPReply(status: 0)
    }

    private final class ResultBox: @unchecked Sendable {
        var result: Result<HTTPReply, ControlError>?
    }
}

public enum CLIRequest {
    /// `http://host:port`, with brackets around an IPv6 literal. A host that
    /// cannot form a URL (`a|b`, `[::1`, `mymac:8788`) is a usage error, never a crash.
    public static func baseURL(host: String, port: Int) throws -> URL {
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        if bare.contains(":") {
            // Only an IPv6 literal may contain a colon (a zone such as %en0 is allowed).
            let address = bare.split(separator: "%", maxSplits: 1).first.map(String.init) ?? bare
            var storage = in6_addr()
            guard inet_pton(AF_INET6, address, &storage) == 1 else { throw invalidHost }
        }
        let address = bare.contains(":") ? "[\(bare)]" : bare
        guard !bare.isEmpty, let url = URL(string: "http://\(address):\(port)"), url.host != nil else { throw invalidHost }
        return url
    }

    static let invalidHost = ControlError(.invalidArgument, "--host must be a host name or an IP address.",
                                          hint: "Give the port separately with --port, for example: --host 100.101.102.103 --port 8788")

    /// A request with sorted query items, so tests see a stable URL. The key,
    /// when present, goes in the Authorization header and nowhere else.
    public static func make(baseURL: URL, path: String, query: [String: String] = [:],
                            method: String = "GET", headers: [String: String] = [:],
                            body: Data? = nil, apiKey: String? = nil, timeout: TimeInterval = 60) -> URLRequest {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = path.hasPrefix("/") ? path : "/" + path
        if !query.isEmpty {
            components.queryItems = query.keys.sorted().map { URLQueryItem(name: $0, value: query[$0]) }
        }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = timeout
        for name in headers.keys.sorted() { request.setValue(headers[name], forHTTPHeaderField: name) }
        if let apiKey, !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        return request
    }
}

/// Turns an HTTP error answer from Voice Hub into a `ControlError`, so the
/// HTTP path and the control channel exit with the same documented codes.
public enum CLIHTTPErrors {
    /// The Whisper models Voice Hub can download (`voice-hub models download`),
    /// the same ids as the app's ModelAssets.
    static let downloadableWhisperModels: Set<String> = ["large-v3", "large-v3-turbo", "base", "small", "medium"]

    static func isDownloadableWhisperModel(_ id: String) -> Bool {
        downloadableWhisperModels.contains(id.lowercased())
    }

    /// `modelRequested` is false when the caller named no model, so the app
    /// used its selected default: a missing model is then "not downloaded".
    public static func map(status: Int, body: Data, modelRequested: Bool = true) -> ControlError {
        let object = (try? JSONValue.decode(body))?.objectValue ?? [:]
        // Plain API errors are {"error":"…"}; the OpenAI routes nest a message.
        let message = object["error"]?.stringValue ?? object["error"]?["message"]?.stringValue ?? "HTTP \(status)"
        let reason = object["reason"]?.stringValue ?? object["error"]?["code"]?.stringValue
        var details: [String: JSONValue] = [:]
        for key in ["available", "voice", "model", "reason", "required_scope"] {
            if let value = object[key] { details[key] = value }
        }
        let detailValue: JSONValue? = details.isEmpty ? nil : .object(details)
        let keyHint = "Pass --api-key or set VOICEHUB_API_KEY. Create a key on the Mac that runs Voice Hub with: voice-hub --yes keys create <name>"
        switch status {
        case 401:
            let text: String
            switch reason {
            case "missing_key": text = "Voice Hub needs an API key for this request."
            case "invalid_key": text = "Voice Hub did not accept this API key."
            case "expired_key": text = "This API key has expired."
            case "revoked_key": text = "This API key was revoked."
            default: text = "Voice Hub refused the request: the API key is missing or not valid."
            }
            return ControlError(.unauthorized, text, hint: keyHint, details: detailValue)
        case 403:
            if reason == "missing_scope" {
                let scope = object["required_scope"]?.stringValue ?? "the needed"
                return ControlError(.forbidden, "This API key does not have the \(scope) scope.",
                                    hint: "Create a key with that scope: voice-hub --yes keys create <name> --scope \(scope)",
                                    details: detailValue)
            }
            return ControlError(.forbidden, "Voice Hub refused the request (HTTP 403): \(message).",
                                hint: "On the Mac that runs Voice Hub, check voice-hub network status.",
                                details: detailValue)
        case 404:
            return ControlError(.notFound, "Not found: \(message).", details: detailValue)
        case 413:
            return ControlError(.invalidArgument, message == "HTTP 413"
                ? "The request is too large. The API accepts up to 512 MiB of audio." : "Too large: \(message).",
                details: detailValue)
        case 429:
            return ControlError(.busy, "Voice Hub is busy: \(message).", hint: "Try again in a moment.")
        case 400:
            switch message {
            case "unknown voice":
                return ControlError(.notFound, "Unknown voice\(object["voice"]?.stringValue.map { " \($0)" } ?? "").",
                                    hint: "List voices with: voice-hub voices", details: detailValue)
            case "unknown model":
                // Not downloaded (exit 9) when the app says so, when the model is
                // one Voice Hub can download, or when nobody named a model (the
                // app's selected default is missing). A name Voice Hub does not
                // know at all is not found (exit 5).
                let id = object["model"]?.stringValue
                let downloadable = id.map(isDownloadableWhisperModel) ?? false
                if reason == "not_installed" || downloadable || !modelRequested {
                    let text: String
                    switch (id, modelRequested) {
                    case (let id?, true): text = "The Whisper model \(id) is not downloaded."
                    case (let id?, false): text = "The selected Whisper model, \(id), is not downloaded."
                    case (nil, _): text = "The selected Whisper model is not downloaded."
                    }
                    let hint = downloadable ? "Download it with: voice-hub models download \(id?.lowercased() ?? "large-v3")"
                        : "See the models with: voice-hub models list. Download one with voice-hub models download large-v3, or choose an installed one with voice-hub settings set stt.model <id>."
                    return ControlError(.unavailable, text, hint: hint, details: detailValue)
                }
                return ControlError(.notFound, "Unknown model\(id.map { " \($0)" } ?? "").",
                                    hint: "List models with: voice-hub models list", details: detailValue)
            case "voice unavailable":
                return ControlError(.unavailable, "That voice is not available in this build.",
                                    hint: "List voices with: voice-hub voices", details: detailValue)
            default:
                if message.localizedCaseInsensitiveContains("format") || message.localizedCaseInsensitiveContains("audio") {
                    return ControlError(.invalidArgument, "Unsupported audio: \(message).", details: detailValue)
                }
                return ControlError(.invalidArgument, "Voice Hub rejected the request: \(message).", details: detailValue)
            }
        case 503:
            // Overload is temporary (exit 8, try again); an engine that is off
            // or has no model is not (exit 9).
            if message == "job queue full" {
                return ControlError(.busy, "Voice Hub's job queue is full.", hint: "Try again in a moment.")
            }
            if message == "server busy" {
                return ControlError(.busy, "Voice Hub is busy: too many requests or uploads at once.",
                                    hint: "Try again in a moment.")
            }
            if message == "kokoro not installed" {
                return ControlError(.unavailable, "The Kokoro voice model is not downloaded.",
                                    hint: "Download it with: voice-hub models download kokoro", details: detailValue)
            }
            let words = message.split(separator: " ")
            if words.count == 2, words[1] == "disabled", ["whisper", "kokoro", "piper"].contains(String(words[0])) {
                return ControlError(.unavailable, "Voice Hub engine unavailable: \(message).",
                                    hint: "Turn it on with: voice-hub models enable \(words[0])", details: detailValue)
            }
            return ControlError(.unavailable, "Voice Hub engine unavailable: \(message).",
                                hint: "Check: voice-hub models list", details: detailValue)
        default:
            return ControlError(.failed, "Voice Hub request failed (HTTP \(status)): \(message).", details: detailValue)
        }
    }
}
