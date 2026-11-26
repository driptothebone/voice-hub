import Foundation
import XCTest
@testable import VoiceHubControl

final class ControlProtocolTests: XCTestCase {
    func testRequestRoundTripUsesSnakeCaseAndDefaults() throws {
        let request = ControlRequest(cmd: "settings.set", args: ["key": "tts.speed", "value": "1.2"],
                                     bodyBytes: 3, id: "abc")
        let line = ControlWire.line(request)
        XCTAssertEqual(line.last, 10)
        let text = String(decoding: line.dropLast(), as: UTF8.self)
        XCTAssertEqual(text, #"{"args":{"key":"tts.speed","value":"1.2"},"body_bytes":3,"cmd":"settings.set","id":"abc","v":1}"#)
        XCTAssertEqual(try ControlWire.decodeRequest(Data(line.dropLast())), request)
        let minimal = try ControlWire.decodeRequest(Data(#"{"v":1,"cmd":"app.info"}"#.utf8))
        XCTAssertEqual(minimal.args, .object([:]))
        XCTAssertEqual(minimal.bodyBytes, 0)
        XCTAssertThrowsError(try ControlWire.decodeRequest(Data(#"{"cmd":"app.info"}"#.utf8)))
    }

    func testJSONValueKeepsBoolsNumbersAndWholeNumbersStable() throws {
        let value: JSONValue = ["flag": true, "zero": 0, "one": 1, "speed": 1.25, "big": .int(3_095_033_483),
                                "none": nil, "list": ["a", 2]]
        let text = value.encodedString()
        XCTAssertEqual(text, #"{"big":3095033483,"flag":true,"list":["a",2],"none":null,"one":1,"speed":1.25,"zero":0}"#)
        XCTAssertEqual(try JSONValue.decode(Data(text.utf8)), value)
        XCTAssertEqual(value["flag"]?.boolValue, true)
        XCTAssertNil(value["one"]?.boolValue, "1 must stay a number, not become true")
        XCTAssertEqual(value["big"]?.intValue, 3_095_033_483)
        XCTAssertNil(value["speed"]?.intValue)
        let bridged = JSONValue(any: try JSONSerialization.jsonObject(with: Data(text.utf8)))
        XCTAssertEqual(bridged, value)
        XCTAssertEqual(JSONValue(any: value.anyValue), value)
    }

    func testIntValueNeverTrapsAndOnlyAcceptsWholeNumbersThatFit() throws {
        let text = #"{"max":9223372036854775807,"min":-9223372036854775808,"huge":1e300,"tiny":-1e300,"#
            + #""half":-0.5,"whole":-3.0,"zero":-0.0,"edge":9007199254740992}"#
        let value = try JSONValue.decode(Data(text.utf8))
        XCTAssertNil(value["max"]?.intValue, "Int.max reads back as 2^63, which does not fit in an Int")
        XCTAssertEqual(value["min"]?.intValue, Int.min)
        XCTAssertNil(value["huge"]?.intValue)
        XCTAssertNil(value["tiny"]?.intValue)
        XCTAssertNil(value["half"]?.intValue)
        XCTAssertEqual(value["whole"]?.intValue, -3)
        XCTAssertEqual(value["zero"]?.intValue, 0)
        XCTAssertEqual(value["edge"]?.intValue, 9_007_199_254_740_992)
        XCTAssertNil(JSONValue.number(.nan).intValue)
        XCTAssertNil(JSONValue.number(.infinity).intValue)
        XCTAssertNil(JSONValue.number(-.infinity).intValue)
        XCTAssertNil(JSONValue.string("3").intValue)

        // Encoding (and the JSONSerialization bridge) falls back to the
        // Double form instead of trapping.
        let outOfRange = JSONValue.number(9_223_372_036_854_775_808)
        XCTAssertEqual(try JSONValue.decode(outOfRange.encoded()), outOfRange)
        XCTAssertEqual(try JSONValue.decode(value.encoded()), value)
        XCTAssertTrue(outOfRange.anyValue is Double)
        XCTAssertEqual(JSONValue(any: value.anyValue), value)
    }

    func testNestingScanCountsBracketsOutsideStringsOnly() {
        func nested(_ depth: Int) -> Data {
            Data((String(repeating: "[", count: depth) + String(repeating: "]", count: depth)).utf8)
        }
        let limit = JSONValue.maximumNestingDepth
        XCTAssertEqual(limit, 64)
        XCTAssertEqual(JSONValue.checkNesting(nested(limit)), .ok)
        XCTAssertEqual(JSONValue.checkNesting(nested(limit + 1)), .tooDeep)
        XCTAssertEqual(JSONValue.checkNesting(Data(#"{"a":[{"b":[1]}]}"#.utf8), limit: 4), .ok)
        XCTAssertEqual(JSONValue.checkNesting(Data(#"{"a":[{"b":[1]}]}"#.utf8), limit: 3), .tooDeep)
        XCTAssertEqual(JSONValue.checkNesting(Data(), limit: 0), .ok)

        // Brackets inside strings are text, including after escaped quotes.
        let inString = #"{"a":"\#(String(repeating: "[{", count: 200))"}"#
        XCTAssertEqual(JSONValue.checkNesting(Data(inString.utf8)), .ok)
        let escapedQuote = #"{"a":"\"\#(String(repeating: "[", count: 200))\""}"#
        XCTAssertEqual(JSONValue.checkNesting(Data(escapedQuote.utf8)), .ok)
        // An escaped backslash ends the escape: the string closes right after
        // it, and the brackets that follow are structure again.
        let escapedBackslash = #"["\\", "# + String(repeating: "[", count: limit) + String(repeating: "]", count: limit + 1)
        XCTAssertEqual(JSONValue.checkNesting(Data(escapedBackslash.utf8)), .tooDeep)
        // Extra closing brackets cannot bank depth for later.
        let banked = String(repeating: "]", count: 100) + String(repeating: "[", count: limit + 1)
        XCTAssertEqual(JSONValue.checkNesting(Data(banked.utf8)), .tooDeep)
        // Non-ASCII UTF-8 never looks like a bracket or a quote.
        XCTAssertEqual(JSONValue.checkNesting(Data(#"{"é":"日本語 [ { \" "}"#.utf8)), .ok)

        // UTF-16 text would hide its brackets from a byte scan, so any NUL
        // byte is refused before a decoder can see it.
        let utf16 = (String(repeating: "[", count: 300) + String(repeating: "]", count: 300)).data(using: .utf16LittleEndian)!
        XCTAssertEqual(JSONValue.checkNesting(utf16), .notUTF8)
        XCTAssertEqual(JSONValue.checkNesting(Data([0x7B, 0x00, 0x7D])), .notUTF8)
    }

    func testDecodersRefuseDeepNestingWithoutRecursing() throws {
        func nested(_ depth: Int, around inner: String = "1") -> String {
            String(repeating: "[", count: depth) + inner + String(repeating: "]", count: depth)
        }
        let limit = JSONValue.maximumNestingDepth
        var expected: JSONValue = 1
        for _ in 0 ..< limit { expected = .array([expected]) }
        XCTAssertEqual(try JSONValue.decode(Data(nested(limit).utf8)), expected)
        XCTAssertThrowsError(try JSONValue.decode(Data(nested(limit + 1).utf8)))
        XCTAssertThrowsError(try JSONValue.decode(Data(#"{"a":1}"#.data(using: .utf16)!)))

        XCTAssertThrowsError(try ControlWire.decodeRequest(Data((#"{"v":1,"cmd":"x","args":"# + nested(limit) + "}").utf8)))
        XCTAssertNoThrow(try ControlWire.decodeRequest(Data((#"{"v":1,"cmd":"x","args":"# + nested(limit - 2) + "}").utf8)))
        // The client refuses a deep line from the app the same way.
        let deepResult = #"{"v":1,"type":"result","id":"1","ok":true,"body_bytes":0,"result":"# + nested(480) + "}"
        XCTAssertThrowsError(try ControlWire.decodeServerLine(Data(deepResult.utf8)))
        let shallowResult = #"{"v":1,"type":"result","id":"1","ok":true,"body_bytes":0,"result":"# + nested(8) + "}"
        guard case .result = try ControlWire.decodeServerLine(Data(shallowResult.utf8)) else { return XCTFail() }

        // A JSONValue inside another Decodable, decoded without the byte scan,
        // still stops at the limit instead of recursing on.
        struct Wrapper: Decodable { let value: JSONValue }
        XCTAssertNoThrow(try JSONDecoder().decode(Wrapper.self, from: Data((#"{"value":"# + nested(limit - 1) + "}").utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(Wrapper.self, from: Data((#"{"value":"# + nested(limit + 40) + "}").utf8)))
    }

    func testDeepLinesAreRefusedOnASmallStackThread() {
        // GCD worker threads (where the server parses requests) have 512 KiB
        // stacks; 480 levels used to overflow one. Every check runs on such a
        // thread, in the debug build the tests use (which needs the most stack).
        func onWorkerThread(_ work: @escaping @Sendable () -> Bool) -> Bool {
            let done = DispatchSemaphore(value: 0)
            let outcome = OutcomeBox()
            DispatchQueue(label: "nesting-test", attributes: .concurrent).async {
                outcome.value = work()
                done.signal()
            }
            XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
            return outcome.value
        }
        func request(args depth: Int) -> Data {
            Data((#"{"v":1,"id":"d","cmd":"x","args":"# + String(repeating: "[", count: depth) + "1"
                + String(repeating: "]", count: depth) + "}").utf8)
        }
        let limit = JSONValue.maximumNestingDepth

        let deep = request(args: 480)
        XCTAssertTrue(onWorkerThread { (try? JSONValue.decode(deep)) == nil })
        XCTAssertTrue(onWorkerThread { (try? ControlWire.decodeRequest(deep)) == nil })

        // The deepest line the limit lets through (the request object plus
        // args nested one level less) still decodes there.
        let deepest = request(args: limit - 1)
        XCTAssertTrue(onWorkerThread { (try? JSONValue.decode(deepest)) != nil })
        XCTAssertTrue(onWorkerThread { (try? ControlWire.decodeRequest(deepest))?.args.arrayValue != nil })

        // Without the byte scan (a JSONValue inside some other Decodable), the
        // coding-path guard alone stops the recursion before the stack runs out.
        struct Wrapper: Decodable { let value: JSONValue }
        let wrapped = Data((#"{"value":"# + String(repeating: "[", count: 480) + "1"
            + String(repeating: "]", count: 480) + "}").utf8)
        XCTAssertTrue(onWorkerThread { (try? JSONDecoder().decode(Wrapper.self, from: wrapped)) == nil })
    }

    func testServerFramesDecodeAndUnknownErrorCodesBecomeFailed() throws {
        let event = ControlWire.line(ControlEvent(id: "1", event: "progress", data: ["bytes": 5]))
        XCTAssertEqual(try ControlWire.decodeServerLine(Data(event.dropLast())),
                       .event(ControlEvent(id: "1", event: "progress", data: ["bytes": 5])))
        let failure = Data(#"{"v":1,"type":"result","id":"1","ok":false,"error":{"code":"from_the_future","message":"x"}}"#.utf8)
        guard case .result(let result) = try ControlWire.decodeServerLine(failure) else { return XCTFail() }
        XCTAssertEqual(result.error?.code, .failed)
        XCTAssertThrowsError(try ControlWire.decodeServerLine(Data(#"{"type":"other"}"#.utf8)))
    }

    func testEveryErrorCodeMapsToTheDocumentedExitCode() {
        let expected: [ControlErrorCode: Int32] = [
            .failed: 1, .internalError: 1, .protocolError: 1, .timeout: 1,
            .badRequest: 2, .invalidArgument: 2, .unknownCommand: 2, .notRunning: 3,
            .unauthorized: 4, .forbidden: 4, .notFound: 5, .confirmationRequired: 6,
            .needsHuman: 7, .busy: 8, .unavailable: 9,
        ]
        XCTAssertEqual(Set(expected.keys), Set(ControlErrorCode.allCases))
        for (code, exit) in expected { XCTAssertEqual(code.exitCode.rawValue, exit, code.rawValue) }
    }

    func testReplierWritesEventsThenOneResultWithBody() {
        let recorder = ControlReplyRecorder()
        let reply = recorder.replier(requestID: "r1")
        reply.event("progress", ["bytes": 1])
        reply.succeed(["status": 200], body: Data("RIFF".utf8))
        reply.fail(.failed, "ignored: only the first result counts")
        reply.event("progress", ["bytes": 2])
        XCTAssertTrue(recorder.wait(timeout: 1))
        XCTAssertEqual(recorder.events.map(\.event), ["progress"])
        XCTAssertEqual(recorder.result?.ok, true)
        XCTAssertEqual(recorder.result?.id, "r1")
        XCTAssertEqual(recorder.result?.bodyBytes, 4)
        XCTAssertEqual(recorder.body, Data("RIFF".utf8))
        XCTAssertTrue(recorder.closed)
        XCTAssertFalse(reply.isConnected)
    }

    func testReplierStopsWritingAfterThePeerHangsUp() {
        var writes = 0
        var closed = false
        let reply = ControlReplier(requestID: "x", write: { _ in writes += 1; return false }, close: { closed = true })
        reply.event("progress", [:])
        reply.event("progress", [:])
        reply.fail(.failed, "nobody is listening")
        XCTAssertEqual(writes, 1)
        XCTAssertTrue(closed)
    }

    func testSocketPathResolution() {
        let home = "/var/empty/someone"
        #if os(Linux)
        // voice-hub-server's XDG data folder; a relative XDG_DATA_HOME is ignored.
        XCTAssertEqual(ControlEndpoint.socketPath(environment: [:], bundleIdentifier: nil, homeDirectory: home),
                       "/var/empty/someone/.local/share/voicehub/control/voicehub.sock")
        XCTAssertEqual(ControlEndpoint.socketPath(environment: ["XDG_DATA_HOME": "/data/x"], bundleIdentifier: nil, homeDirectory: home),
                       "/data/x/voicehub/control/voicehub.sock")
        XCTAssertEqual(ControlEndpoint.socketPath(environment: ["XDG_DATA_HOME": "rel"], bundleIdentifier: nil, homeDirectory: home),
                       "/var/empty/someone/.local/share/voicehub/control/voicehub.sock")
        XCTAssertEqual(ControlEndpoint.homeDirectory(environment: ["HOME": "/srv/u"]) { "/pw/home" }, "/srv/u")
        XCTAssertEqual(ControlEndpoint.homeDirectory(environment: ["HOME": "relative"]) { "/pw/home" }, "/pw/home")
        #else
        XCTAssertEqual(ControlEndpoint.socketPath(environment: [:], bundleIdentifier: "com.example.voicehub", homeDirectory: home),
                       "/var/empty/someone/Library/Application Support/VoiceHub/control/voicehub.sock")
        XCTAssertEqual(ControlEndpoint.socketPath(environment: [:], bundleIdentifier: "com.example.voicehub.candidate", homeDirectory: home),
                       "/var/empty/someone/Library/Application Support/VoiceHubCandidate/control/voicehub.sock")
        XCTAssertEqual(ControlEndpoint.homeDirectory(environment: ["HOME": "/srv/u"]) { "/pw/home" }, "/pw/home",
                       "macOS keeps the account's home")
        #endif
        XCTAssertEqual(ControlEndpoint.socketPath(environment: ["VOICEHUB_APP_SUPPORT_DIR": "/tmp/vh"], bundleIdentifier: nil, homeDirectory: home),
                       "/tmp/vh/control/voicehub.sock")
        XCTAssertEqual(ControlEndpoint.socketPath(environment: ["VOICEHUB_CONTROL_SOCKET": "/tmp/s.sock", "VOICEHUB_APP_SUPPORT_DIR": "/tmp/vh"],
                                                  bundleIdentifier: nil, homeDirectory: home), "/tmp/s.sock")
        XCTAssertTrue(ControlEndpoint.fits(String(repeating: "a", count: 103)))
        XCTAssertFalse(ControlEndpoint.fits(String(repeating: "a", count: 104)))
    }
    /// A result over one 1 MiB line goes as the length-delimited body,
    /// flagged result_in_body; a small one stays on the result line.
    func testOversizedResultsTravelAsTheBody() throws {
        let big: JSONValue = ["text": .string(String(repeating: "x", count: ControlProtocol.maximumLineBytes))]
        var wire = Data()
        let reply = ControlReplier(requestID: "big", write: { wire.append($0); return true }, close: {})
        reply.succeed(big)
        let newline = try XCTUnwrap(wire.firstIndex(of: 10))
        guard case .result(let result) = try ControlWire.decodeServerLine(Data(wire[..<newline])) else { return XCTFail() }
        XCTAssertEqual(result.resultInBody, true)
        XCTAssertNil(result.result)
        let body = Data(wire[(newline + 1)...])
        XCTAssertEqual(result.bodyBytes, body.count)
        XCTAssertEqual(try result.decodedResult(body: body).result, big)

        let recorder = ControlReplyRecorder()
        recorder.replier().succeed(big)
        XCTAssertEqual(recorder.result?.result, big, "the recorder decodes it too")

        var small = Data()
        ControlReplier(requestID: "s", write: { small.append($0); return true }, close: {}).succeed(["a": 1])
        XCTAssertFalse(String(decoding: small, as: UTF8.self).contains("result_in_body"))
    }
}

/// Carries one result back from a worker thread.
private final class OutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }

}
