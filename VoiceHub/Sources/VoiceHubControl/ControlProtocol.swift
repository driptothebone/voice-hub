import Foundation

/// Wire protocol of Voice Hub's local control channel: the Unix domain socket
/// the running app owns and the `voice-hub` command uses. One request per
/// connection. The client sends one JSON line (`ControlRequest`) and then
/// exactly `body_bytes` raw bytes; the app answers with zero or more event
/// lines (`ControlEvent`), then one result line (`ControlResult`) followed by
/// its `body_bytes` raw bytes, and closes the connection.
///
/// This file is shared by the app and the command-line tool, so both always
/// agree on the format. Keep it free of AppKit and of any app state.
public enum ControlProtocol {
    public static let version = 1
    /// Largest request or response JSON line, newline excluded.
    public static let maximumLineBytes = 1 << 20
    /// Largest binary body (the HTTP API's audio upload limit).
    public static let maximumBodyBytes = 512 * 1024 * 1024
}

// MARK: - JSON value

/// A JSON document as a value: what control commands take as arguments and
/// return as results. Encodes with sorted keys so output is stable.
public enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public subscript(key: String) -> JSONValue? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    public var isNull: Bool { self == .null }
    public var boolValue: Bool? { if case .bool(let value) = self { return value }; return nil }
    public var doubleValue: Double? { if case .number(let value) = self { return value }; return nil }
    public var stringValue: String? { if case .string(let value) = self { return value }; return nil }
    public var arrayValue: [JSONValue]? { if case .array(let value) = self { return value }; return nil }
    public var objectValue: [String: JSONValue]? { if case .object(let value) = self { return value }; return nil }

    /// Whole numbers that fit in an Int; anything else (a fraction, a number
    /// past Int's range such as 9223372036854775807, which a Double holds as
    /// 2^63, or a NaN) is nil. Never traps.
    public var intValue: Int? {
        guard case .number(let value) = self else { return nil }
        return Int(exactly: value)
    }

    public static func int<T: BinaryInteger>(_ value: T) -> JSONValue { .number(Double(value)) }

    /// `nil` becomes `.null`; handy for optional result fields.
    public static func optional(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }

    /// Bridges a `JSONSerialization` value (dictionaries, arrays, NSNumber…).
    /// Unknown types become `.null` rather than trapping.
    public init(any: Any?) {
        switch any {
        case nil, is NSNull: self = .null
        case let value as JSONValue: self = value
        case let value as String: self = .string(value)
        case let value as NSNumber:
            // NSNumber hides Bool; check its Objective-C type to keep true/false.
            #if canImport(Darwin)
            let isBool = CFGetTypeID(value) == CFBooleanGetTypeID()
            #else
            let isBool = value === NSNumber(value: true) || value === NSNumber(value: false)
                || type(of: value) != NSNumber.self && String(cString: value.objCType) == "c"
            #endif
            if isBool { self = .bool(value.boolValue) }
            else { self = .number(value.doubleValue) }
        case let value as Bool: self = .bool(value)
        case let value as Int: self = .number(Double(value))
        case let value as Double: self = .number(value)
        case let value as [Any]: self = .array(value.map { JSONValue(any: $0) })
        case let value as [String: Any]: self = .object(value.mapValues { JSONValue(any: $0) })
        default: self = .null
        }
    }

    /// The `JSONSerialization`-compatible form (whole numbers become Int).
    public var anyValue: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .number(let value): return intValue.map { $0 as Any } ?? value
        case .string(let value): return value
        case .array(let value): return value.map(\.anyValue)
        case .object(let value): return value.mapValues(\.anyValue)
        }
    }

    /// Stable JSON text: sorted keys, no escaped slashes.
    public func encoded(pretty: Bool = false) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty
            ? [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
            : [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)) ?? Data("null".utf8)
    }

    public func encodedString(pretty: Bool = false) -> String {
        String(decoding: encoded(pretty: pretty), as: UTF8.self)
    }

    /// Refuses text nested deeper than `maximumNestingDepth` before decoding.
    public static func decode(_ data: Data) throws -> JSONValue {
        try requireShallow(data)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }
}

// MARK: - Nesting limit

extension JSONValue {
    /// The deepest array/object nesting the decoders accept. Real control
    /// traffic stays under ten levels. Decoding recurses once per level with
    /// large stack frames, and a connection thread has only a 512 KiB stack,
    /// so a line a few hundred levels deep would otherwise crash the app.
    public static let maximumNestingDepth = 64

    /// What a byte scan of JSON text found, before any decoder sees it.
    public enum NestingCheck: Equatable, Sendable {
        case ok
        /// Arrays or objects nest deeper than the limit.
        case tooDeep
        /// The text holds a NUL byte. UTF-8 JSON never does, while UTF-16 or
        /// UTF-32 text (which JSONDecoder also reads) always has some, and a
        /// byte scan cannot follow those encodings.
        case notUTF8
    }

    /// One pass over the bytes, no allocation: counts `[` and `{` outside
    /// strings (honouring `\` escapes) and stops at the first level past
    /// `limit`. Malformed text that passes is left to the decoder to refuse.
    public static func checkNesting(_ data: Data, limit: Int = maximumNestingDepth) -> NestingCheck {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> NestingCheck in
            var depth = 0
            var inString = false
            var escaped = false
            for byte in bytes {
                if byte == 0 { return .notUTF8 }
                if inString {
                    if escaped { escaped = false }
                    else if byte == 0x5C { escaped = true }       // backslash
                    else if byte == 0x22 { inString = false }     // closing quote
                    continue
                }
                switch byte {
                case 0x22: inString = true                        // opening quote
                case 0x5B, 0x7B:                                   // [ {
                    depth += 1
                    if depth > limit { return .tooDeep }
                case 0x5D, 0x7D: depth = max(0, depth - 1)         // ] }
                default: break
                }
            }
            return .ok
        }
    }

    /// Throws a `DecodingError` unless `checkNesting` says `.ok`.
    static func requireShallow(_ data: Data) throws {
        switch checkNesting(data) {
        case .ok: return
        case .tooDeep:
            throw DecodingError.dataCorrupted(.init(codingPath: [],
                debugDescription: "JSON nested more than \(maximumNestingDepth) levels deep"))
        case .notUTF8:
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "not UTF-8 JSON"))
        }
    }
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        // Second guard for a JSONValue inside another Decodable that was
        // decoded without the byte scan: stop recursing past the limit.
        let path = decoder.codingPath
        guard path.count <= Self.maximumNestingDepth else {
            throw DecodingError.dataCorrupted(.init(codingPath: path,
                debugDescription: "JSON nested more than \(Self.maximumNestingDepth) levels deep"))
        }
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let value = try? container.decode(Bool.self) { self = .bool(value); return }
        if let value = try? container.decode(Double.self) { self = .number(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        if let value = try? container.decode([JSONValue].self) { self = .array(value); return }
        if let value = try? container.decode([String: JSONValue].self) { self = .object(value); return }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "not a JSON value")
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value):
            // Whole numbers print without a fraction ("3", not "3.0").
            if let whole = intValue { try container.encode(whole) } else { try container.encode(value) }
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

extension JSONValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
                     ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral,
                     ExpressibleByDictionaryLiteral {
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

// MARK: - Errors and exit codes

/// Stable error codes on the wire. Each maps to one documented CLI exit code.
public enum ControlErrorCode: String, Codable, Sendable, CaseIterable {
    case failed = "failed"
    case internalError = "internal"
    case protocolError = "protocol"
    case timeout = "timeout"
    case badRequest = "bad_request"
    case invalidArgument = "invalid_argument"
    case unknownCommand = "unknown_command"
    case notRunning = "not_running"
    case unauthorized = "unauthorized"
    case forbidden = "forbidden"
    case notFound = "not_found"
    case confirmationRequired = "confirmation_required"
    case needsHuman = "needs_human"
    case busy = "busy"
    case unavailable = "unavailable"

    /// A code from a newer app that this build does not know is a plain failure.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ControlErrorCode(rawValue: raw) ?? .failed
    }

    public var exitCode: CLIExitCode {
        switch self {
        case .failed, .internalError, .protocolError, .timeout: return .failed
        case .badRequest, .invalidArgument, .unknownCommand: return .usage
        case .notRunning: return .notRunning
        case .unauthorized, .forbidden: return .unauthorized
        case .notFound: return .notFound
        case .confirmationRequired: return .confirmationRequired
        case .needsHuman: return .needsHuman
        case .busy: return .busy
        case .unavailable: return .unavailable
        }
    }
}

/// Documented exit codes of the `voice-hub` command (docs/CLI.md).
public enum CLIExitCode: Int32, Sendable, CaseIterable {
    case ok = 0
    case failed = 1
    case usage = 2
    case notRunning = 3
    case unauthorized = 4
    case notFound = 5
    case confirmationRequired = 6
    case needsHuman = 7
    case busy = 8
    case unavailable = 9
}

public struct ControlError: Error, Codable, Equatable, LocalizedError, Sendable {
    public var code: ControlErrorCode
    public var message: String
    /// The next step for a person or agent, e.g. "voice-hub app launch".
    public var hint: String?
    /// Extra machine-readable context, e.g. the allowed values.
    public var details: JSONValue?

    public init(_ code: ControlErrorCode, _ message: String, hint: String? = nil, details: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.hint = hint
        self.details = details
    }

    public var errorDescription: String? { message }

    public var json: JSONValue {
        var object: [String: JSONValue] = ["code": .string(code.rawValue), "message": .string(message)]
        object["hint"] = .optional(hint)
        if let details { object["details"] = details }
        return .object(object)
    }

    public static func notRunning(_ message: String = "Voice Hub is not running.") -> ControlError {
        ControlError(.notRunning, message, hint: "Start it with: voice-hub app launch")
    }
}

// MARK: - Frames

public struct ControlRequest: Codable, Equatable, Sendable {
    public var v: Int
    public var id: String
    public var cmd: String
    public var args: JSONValue
    public var bodyBytes: Int

    enum CodingKeys: String, CodingKey { case v, id, cmd, args, bodyBytes = "body_bytes" }

    public init(cmd: String, args: JSONValue = .object([:]), bodyBytes: Int = 0, id: String = UUID().uuidString) {
        self.v = ControlProtocol.version
        self.id = id
        self.cmd = cmd
        self.args = args
        self.bodyBytes = bodyBytes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        cmd = try c.decode(String.self, forKey: .cmd)
        args = try c.decodeIfPresent(JSONValue.self, forKey: .args) ?? .object([:])
        bodyBytes = try c.decodeIfPresent(Int.self, forKey: .bodyBytes) ?? 0
    }
}

public struct ControlEvent: Codable, Equatable, Sendable {
    public var v: Int = ControlProtocol.version
    public var type: String = "event"
    public var id: String
    public var event: String
    public var data: JSONValue

    public init(id: String, event: String, data: JSONValue) {
        self.id = id
        self.event = event
        self.data = data
    }
}

public struct ControlResult: Codable, Equatable, Sendable {
    public var v: Int = ControlProtocol.version
    public var type: String = "result"
    public var id: String
    public var ok: Bool
    public var result: JSONValue?
    public var error: ControlError?
    public var bodyBytes: Int
    /// True when the result JSON is too large for one line (over 1 MiB): it
    /// is then the body, `result` is absent, and the client decodes the body
    /// as the result. Never set together with a binary body.
    public var resultInBody: Bool?

    enum CodingKeys: String, CodingKey {
        case v, type, id, ok, result, error, bodyBytes = "body_bytes", resultInBody = "result_in_body"
    }

    public init(id: String, ok: Bool, result: JSONValue? = nil, error: ControlError? = nil, bodyBytes: Int = 0,
                resultInBody: Bool? = nil) {
        self.id = id
        self.ok = ok
        self.result = result
        self.error = error
        self.bodyBytes = bodyBytes
        self.resultInBody = resultInBody
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? ControlProtocol.version
        type = try c.decodeIfPresent(String.self, forKey: .type) ?? "result"
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        ok = try c.decode(Bool.self, forKey: .ok)
        result = try c.decodeIfPresent(JSONValue.self, forKey: .result)
        error = try c.decodeIfPresent(ControlError.self, forKey: .error)
        bodyBytes = try c.decodeIfPresent(Int.self, forKey: .bodyBytes) ?? 0
        resultInBody = try c.decodeIfPresent(Bool.self, forKey: .resultInBody)
    }

    /// The result, wherever it travelled: on the result line, or as the body
    /// when it was too large for one line. Throws when that body is not JSON.
    public func decodedResult(body: Data) throws -> (result: JSONValue, body: Data) {
        guard resultInBody == true else { return (result ?? .object([:]), body) }
        return (try JSONValue.decode(body), Data())
    }
}

/// One line read from the app: an event or the final result.
public enum ControlServerFrame: Equatable, Sendable {
    case event(ControlEvent)
    case result(ControlResult)
}

public enum ControlWire {
    /// JSON line (sorted keys) terminated by "\n".
    public static func line<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = (try? encoder.encode(value)) ?? Data("{}".utf8)
        data.append(10)
        return data
    }

    /// Both decoders refuse a line nested deeper than
    /// `JSONValue.maximumNestingDepth` before any JSON decoder runs.
    public static func decodeRequest(_ line: Data) throws -> ControlRequest {
        try JSONValue.requireShallow(line)
        return try JSONDecoder().decode(ControlRequest.self, from: line)
    }

    public static func decodeServerLine(_ line: Data) throws -> ControlServerFrame {
        let value = try JSONValue.decode(line)
        switch value["type"]?.stringValue {
        case "event": return .event(try JSONDecoder().decode(ControlEvent.self, from: line))
        case "result": return .result(try JSONDecoder().decode(ControlResult.self, from: line))
        default: throw ControlError(.protocolError, "Voice Hub sent an unknown control frame.")
        }
    }
}

// MARK: - Replying (used by the app's command handlers)

/// Writes one command's events and its single final result. Thread-safe: a
/// handler may reply from any queue. Only the first `succeed`/`fail` counts.
/// The socket layer supplies `write` (returns false once the peer is gone) and
/// `close`; tests supply closures that record the frames.
public final class ControlReplier: @unchecked Sendable {
    private let requestID: String
    private let write: (Data) -> Bool
    private let close: () -> Void
    private let lock = NSLock()
    private var finished = false
    private var peerGone = false

    public init(requestID: String, write: @escaping (Data) -> Bool, close: @escaping () -> Void) {
        self.requestID = requestID
        self.write = write
        self.close = close
    }

    /// False once a write failed (the caller hung up). Long work may continue;
    /// it just has nobody left to tell.
    public var isConnected: Bool {
        lock.lock(); defer { lock.unlock() }
        return !peerGone && !finished
    }

    public var isFinished: Bool {
        lock.lock(); defer { lock.unlock() }
        return finished
    }

    public func event(_ name: String, _ data: JSONValue) {
        lock.lock(); defer { lock.unlock() }
        guard !finished, !peerGone else { return }
        if !write(ControlWire.line(ControlEvent(id: requestID, event: name, data: data))) { peerGone = true }
    }

    public func succeed(_ result: JSONValue, body: Data? = nil) {
        if body?.isEmpty ?? true {
            // A result line over 1 MiB would be refused by the client: send
            // the result JSON as the length-delimited body instead.
            let line = ControlWire.line(ControlResult(id: requestID, ok: true, result: result))
            if line.count - 1 > ControlProtocol.maximumLineBytes {
                let payload = result.encoded()
                finish(ControlResult(id: requestID, ok: true, bodyBytes: payload.count, resultInBody: true),
                       body: payload)
                return
            }
        }
        finish(ControlResult(id: requestID, ok: true, result: result, bodyBytes: body?.count ?? 0), body: body)
    }

    public func fail(_ error: ControlError) {
        finish(ControlResult(id: requestID, ok: false, error: error), body: nil)
    }

    public func fail(_ code: ControlErrorCode, _ message: String, hint: String? = nil, details: JSONValue? = nil) {
        fail(ControlError(code, message, hint: hint, details: details))
    }

    private func finish(_ result: ControlResult, body: Data?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        if !peerGone {
            var frame = ControlWire.line(result)
            if let body, !body.isEmpty { frame.append(body) }
            if !write(frame) { peerGone = true }
        }
        lock.unlock()
        close()
    }
}

/// Records what a handler replied, for tests of command handlers.
public final class ControlReplyRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var buffer = Data()
    public private(set) var closed = false

    public init() {}

    public func replier(requestID: String = "test") -> ControlReplier {
        ControlReplier(requestID: requestID, write: { [weak self] data in
            guard let self else { return false }
            self.lock.lock(); self.buffer.append(data); self.lock.unlock()
            return true
        }, close: { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.closed = true; self.lock.unlock()
            self.done.signal()
        })
    }

    /// Waits for the final result. Returns false on timeout.
    @discardableResult
    public func wait(timeout: TimeInterval = 5) -> Bool {
        done.wait(timeout: .now() + timeout) == .success
    }

    /// The events written so far, in order.
    public var events: [ControlEvent] { frames().events }

    /// The final result, once written.
    public var result: ControlResult? { frames().result }

    /// Body bytes that followed the result line.
    public var body: Data { frames().body }

    private func frames() -> (events: [ControlEvent], result: ControlResult?, body: Data) {
        lock.lock(); let data = buffer; lock.unlock()
        var events: [ControlEvent] = []
        var cursor = data.startIndex
        while let newline = data[cursor...].firstIndex(of: 10) {
            let line = data[cursor..<newline]
            cursor = data.index(after: newline)
            switch try? ControlWire.decodeServerLine(Data(line)) {
            case .event(let event): events.append(event)
            case .result(var result):
                var body = Data(data[cursor..<min(data.endIndex, cursor + result.bodyBytes)])
                if let decoded = try? result.decodedResult(body: body), result.resultInBody == true {
                    result.result = decoded.result
                    result.resultInBody = nil
                    body = decoded.body
                }
                return (events, result, body)
            case nil: break
            }
        }
        return (events, nil, Data())
    }
}

// MARK: - Client side

/// The CLI depends on this protocol, so tests can replace the socket.
public protocol ControlTransport {
    /// Sends one request and returns its result. Throws `ControlError`: the
    /// app's own error when it answers `ok: false`, `.notRunning` when nothing
    /// listens on the socket, `.protocolError`/`.timeout` otherwise.
    func send(_ request: ControlRequest, body: Data?, timeout: TimeInterval?,
              onEvent: (ControlEvent) -> Void) throws -> ControlReply
}

public struct ControlReply: Equatable, Sendable {
    public let result: JSONValue
    public let body: Data

    public init(result: JSONValue, body: Data = Data()) {
        self.result = result
        self.body = body
    }
}

// MARK: - Where the socket lives

public enum ControlEndpoint {
    /// `sockaddr_un.sun_path` holds 104 bytes including the terminating NUL.
    public static let maximumPathBytes = 103
    public static let socketDirectoryName = "control"
    public static let socketFileName = "voicehub.sock"

    public static func socketPath(appSupportDir: String) -> String {
        "\(appSupportDir)/\(socketDirectoryName)/\(socketFileName)"
    }

    /// The Application Support folder the app uses, computed the same way the
    /// app's `Paths.appSupportDir` does, so the CLI finds the right socket.
    public static func appSupportDir(environment: [String: String], bundleIdentifier: String?,
                                     homeDirectory: String) -> String {
        if let override = environment["VOICEHUB_APP_SUPPORT_DIR"], !override.isEmpty { return override }
        #if os(Linux)
        // voice-hub-server's data folder (Paths.linuxDataDir): XDG_DATA_HOME
        // when it is absolute, else ~/.local/share.
        if let xdg = environment["XDG_DATA_HOME"], xdg.hasPrefix("/") { return "\(xdg)/voicehub" }
        return "\(homeDirectory)/.local/share/voicehub"
        #else
        let folder = bundleIdentifier?.hasSuffix(".candidate") == true ? "VoiceHubCandidate" : "VoiceHub"
        return "\(homeDirectory)/Library/Application Support/\(folder)"
        #endif
    }

    /// The home folder both sides use. On Linux an absolute `$HOME` wins over
    /// the password database, as for any Unix program (systemd sets it for
    /// user services), so the server and the command agree on the data folder.
    public static func homeDirectory(environment: [String: String] = ProcessInfo.processInfo.environment,
                                     fallback: () -> String) -> String {
        #if os(Linux)
        if let home = environment["HOME"], home.hasPrefix("/") { return home }
        #endif
        return fallback()
    }

    /// `VOICEHUB_CONTROL_SOCKET` wins; otherwise `<appSupport>/control/voicehub.sock`.
    public static func socketPath(environment: [String: String], bundleIdentifier: String?,
                                  homeDirectory: String) -> String {
        if let override = environment["VOICEHUB_CONTROL_SOCKET"], !override.isEmpty { return override }
        return socketPath(appSupportDir: appSupportDir(environment: environment,
                                                       bundleIdentifier: bundleIdentifier,
                                                       homeDirectory: homeDirectory))
    }

    public static func fits(_ path: String) -> Bool { path.utf8.count <= maximumPathBytes }
}
