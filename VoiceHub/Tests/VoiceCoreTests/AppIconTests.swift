import AppKit
import CryptoKit
import XCTest
@testable import VoiceCore

/// Owner spec 2026-10-01: one dock icon, the approved red pixel mic inside the
/// CRT TV. The repo used to ship an older generated icon (91307bd5…).
final class AppIconTests: XCTestCase {
    static let approvedSHA256 = "e803816d1bb215975f6e465becb1b596a2d9e76a93675b531f848036186b665c"

    private var packageRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    func testShippedDockIconIsTheApprovedIdentity() throws {
        let shipped = packageRoot.appendingPathComponent("Resources/VoiceHub.icns")
        XCTAssertEqual(try sha256(shipped), Self.approvedSHA256)
    }

    func testShippedIconMatchesTheIdentityAssetWhenPresent() throws {
        let asset = packageRoot.deletingLastPathComponent()
            .appendingPathComponent("assets/identity/VoiceHub-identity.icns")
        guard FileManager.default.fileExists(atPath: asset.path) else {
            throw XCTSkip("identity assets are not part of this tree")
        }
        XCTAssertEqual(try sha256(asset), Self.approvedSHA256)
    }

    func testBuildScriptPinsTheSameIcon() throws {
        let script = try String(contentsOf: packageRoot.appendingPathComponent("build.sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("APP_ICON_SHA256=\(Self.approvedSHA256)"))
    }

    /// Spec: never put the Dock icon anywhere else in the UI. Only the
    /// headless RenderCheck harness may set it (to emulate the app bundle).
    func testAppUIDoesNotDrawTheDockIcon() throws {
        let sources = packageRoot.appendingPathComponent("Sources/VoiceCore")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "RenderCheck.swift" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("applicationIconImage"), file.lastPathComponent)
        }
    }

    /// The header icon per theme: Retro = the pixel mic (coloured, not a
    /// template); Standard = today's 5-bar logo, tinted red by the view.
    func testHeaderIconPerTheme() {
        let retro = HeaderGlyph.image(for: .retro)
        XCTAssertFalse(retro.isTemplate, "the pixel mic carries its own red")
        XCTAssertEqual(retro.size, NSSize(width: MenuBarIcon.width(.idle), height: MenuBarIcon.height))
        let standard = HeaderGlyph.image(for: .standard)
        XCTAssertTrue(standard.isTemplate, "the 5-bar logo takes the accent tint")
        XCTAssertEqual(standard.size, VoiceAppDelegate.drawLogo().size)
        XCTAssertEqual(standard.tiffRepresentation, VoiceAppDelegate.drawLogo().tiffRepresentation,
                       "Standard's header is today's menu-bar logo drawing")
    }
}
