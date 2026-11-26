import Foundation
import XCTest
import VoiceHubControl
@testable import VoiceCore

/// Settings → Agents → the `voice-hub` command row (#101): what it says and
/// which button it offers, for every state of `~/.local/bin/voice-hub`.
final class CommandLineToolSettingsTests: XCTestCase {
    private func row(_ state: CommandLineToolLink.State, removed: Bool = false, tool: Bool = true) -> CommandLineToolSettings {
        CommandLineToolSettings.make(state: state, removedByUser: removed, toolExists: tool)
    }

    func testEachStateOffersTheRightButton() {
        XCTAssertEqual(row(.linked).action, .remove)
        XCTAssertEqual(row(.missing).action, .install)
        XCTAssertEqual(row(.missing, removed: true).action, .install, "Settings can put a removed link back")
        XCTAssertEqual(row(.otherCopy(target: "/A/Voice Hub.app/Contents/MacOS/voice-hub", present: true)).action, .install)
        XCTAssertEqual(row(.otherCopy(target: "/A/Voice Hub.app/Contents/MacOS/voice-hub", present: false)).action, .install)
        XCTAssertEqual(row(.foreign).action, .none, "never a button that could touch another program's file")
        XCTAssertTrue(row(.foreign).warning)
        XCTAssertEqual(row(.missing, tool: false), .noTool)
        XCTAssertEqual(row(.otherCopy(target: "/x", present: true), tool: false), .noTool)
        XCTAssertEqual(row(.foreign, tool: false).action, .none)
    }

    func testRemovedSaysItStaysRemoved() {
        XCTAssertNotEqual(row(.missing, removed: true).detailKey, row(.missing).detailKey)
        XCTAssertTrue(row(.missing, removed: true).detailKey.contains("leaves it removed"))
    }

    func testEveryWordHasEnglishAndFrench() throws {
        let root = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func strings(_ locale: String) throws -> [String: String] {
            let url = root.appendingPathComponent("Localizations/\(locale).lproj/Localizable.strings")
            guard let dict = NSDictionary(contentsOf: url) as? [String: String] else { throw XCTSkip("no \(locale) strings") }
            return dict
        }
        let en = try strings("en")
        let fr = try strings("fr")
        let states: [CommandLineToolLink.State] = [.linked, .missing, .foreign, .otherCopy(target: "/x", present: true),
                                                   .otherCopy(target: "/x", present: false)]
        var keys = Set(states.flatMap { [row($0).detailKey, row($0, removed: true).detailKey, row($0, tool: false).detailKey] })
        keys.formUnion([CommandLineToolLink.Failure.Kind.foreign, .noTool, .failed].map(CommandLineToolSettings.failureKey))
        keys.formUnion(["Install", "Remove", "If your shell can't find voice-hub, add ~/.local/bin to your PATH."])
        for key in keys {
            XCTAssertNotNil(en[key], "EN: \(key)")
            XCTAssertNotNil(fr[key], "FR: \(key)")
            XCTAssertNotEqual(fr[key], key, "FR untranslated: \(key)")
        }
    }

    func testTheAppLinksItsOwnBundledTool() {
        let link = CommandLineToolLink.forThisApp(bundlePath: "/Applications/Voice Hub.app", home: "/example-user")
        XCTAssertEqual(link.toolPath, "/Applications/Voice Hub.app/Contents/MacOS/voice-hub")
        XCTAssertEqual(link.linkPath, "/example-user/.local/bin/voice-hub")
    }
}
