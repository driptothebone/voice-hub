import Foundation
import XCTest
@testable import VoiceCore

final class SecurityBoundaryTests: XCTestCase {
    func testMalformedQueriesAreRejectedBeforeAuthWithoutTrapping() throws {
        for query in ["=", "==", "=value", "a=b&=&c=d"] {
            let request = Data("GET /jobs?\(query) HTTP/1.1\r\nHost: localhost:8788\r\n\r\n".utf8)
            let head = try XCTUnwrap(VoiceModelsServer.parseHead(request)).1
            XCTAssertTrue(head.malformed, query)
        }
        let head = try XCTUnwrap(VoiceModelsServer.parseHead(Data(
            "GET /jobs?empty=&flag&value=a=b HTTP/1.1\r\nHost: localhost:8788\r\n\r\n".utf8))).1
        XCTAssertFalse(head.malformed)
        XCTAssertEqual(head.query, ["empty": "", "flag": "", "value": "a=b"])
    }

    func testHostRejectsDNSNamesAndAmbiguousAuthorities() {
        for host in ["localhost:8788", "127.0.0.1:8788", "[::1]:8788", "192" + ".168.1.4:8788", "100.64.0.1:8788"] {
            XCTAssertTrue(VoiceModelsServer.validHost(host, port: 8788, scope: .network), host)
        }
        for host in ["evil.example:8788", "localhost.evil:8788", "localhost", "localhost:80", "127.0.0.1:8788@evil", "::1:8788", "8.8.8.8:8788", "[::1]:8788:80", ""] {
            XCTAssertFalse(VoiceModelsServer.validHost(host, port: 8788, scope: .network), host)
        }
        XCTAssertFalse(VoiceModelsServer.validHost(nil, port: 8788, scope: .network))
        XCTAssertEqual(VoiceModelsServer.browserOriginPreflight(headers: ["origin": "http://localhost:8788"])?.status, 403)
    }

    func testEveryRemotePolicyFailsClosedWithoutAUsableKey() {
        for scope in [ServerBindScope.loopback, .lanOnly, .tailscaleOnly, .network] {
            XCTAssertEqual(scope.effective(hasUsableRemoteKey: false), .loopback)
            XCTAssertEqual(scope.effective(hasUsableRemoteKey: true), scope)
            XCTAssertEqual(scope.effective(hasUsableRemoteKey: false).bindHost, "127.0.0.1")
        }
    }

    func testTTSCapsBothCharactersAndBytes() {
        XCTAssertTrue(Services.acceptsTTSText(String(repeating: "a", count: 32_000)))
        XCTAssertFalse(Services.acceptsTTSText(String(repeating: "a", count: 32_001)))
        // Combining marks can make a single Swift Character span huge input.
        XCTAssertFalse(Services.acceptsTTSText("a" + String(repeating: "\u{0301}", count: 64_001)))
    }

    func testOversizeDecodedOutputIsRejectedAndDeleted() throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        let code = "import sys; f=open(sys.argv[1], 'wb'); f.seek(116000000); f.write(b'x'); f.close()"
        XCTAssertFalse(Services.runNormalizationCommand(executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-I", "-B", "-c", code, output.path], outputPath: output.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testHelperEnvironmentDropsSecretsAndLoaderOverrides() {
        let env = Services.subprocessEnvironment(baseEnvironment: [
            "HOME": "/tmp/home", "PATH": "/unsafe", "AWS_SECRET_ACCESS_KEY": "secret",
            "PYTHONPATH": "/unsafe", "DYLD_LIBRARY_PATH": "/unsafe", "BASH_ENV": "/unsafe",
            "VOICEHUB_MODELS_ROOT": "/tmp/models"], bundleRoot: nil)
        for key in ["AWS_SECRET_ACCESS_KEY", "PYTHONPATH", "DYLD_LIBRARY_PATH", "BASH_ENV"] {
            XCTAssertNil(env[key])
        }
        XCTAssertFalse(env["PATH", default: ""].contains("unsafe"))
        XCTAssertEqual(env["VOICEHUB_MODELS_ROOT"], "/tmp/models")
    }

    func testDiagnosticsPermissionsRotationAndSymlinkRefusal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("logs/log")
        Diagnostics.log("first", to: log.path)
        let attributes = try FileManager.default.attributesOfItem(atPath: log.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let directory = try FileManager.default.attributesOfItem(atPath: log.deletingLastPathComponent().path)
        XCTAssertEqual((directory[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        try Data(repeating: 65, count: Diagnostics.maximumBytes).write(to: log)
        Diagnostics.log("rotated", to: log.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: log.path + ".1"))
        XCTAssertLessThan(try Data(contentsOf: log).count, 100)
        try FileManager.default.removeItem(at: log)
        let target = root.appendingPathComponent("target")
        try Data("untouched".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: log, withDestinationURL: target)
        Diagnostics.log("must not append", to: log.path)
        XCTAssertEqual(try String(contentsOf: target), "untouched")
    }
}
