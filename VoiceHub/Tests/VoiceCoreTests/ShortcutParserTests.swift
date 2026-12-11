import Carbon
import XCTest
@testable import VoiceCore

/// `voice-hub settings set shortcuts.… <value>`: typed shortcuts parse to the
/// same Carbon codes the Macros recorder stores, print back canonically, and
/// are refused for exactly the reasons the recorder refuses them.
final class ShortcutParserTests: XCTestCase {
    private func key(_ code: Int, _ mods: Int = 0) -> HotkeyConfig {
        HotkeyConfig(keyCode: UInt32(code), modifiers: UInt32(mods))
    }

    private func failure(_ text: String, file: StaticString = #filePath, line: UInt = #line) -> ShortcutParser.Failure? {
        do {
            _ = try ShortcutParser.parse(text)
            XCTFail("\(text) should be refused", file: file, line: line)
            return nil
        } catch let failure as ShortcutParser.Failure {
            return failure
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
            return nil
        }
    }

    func testSpecExamplesParse() throws {
        XCTAssertEqual(try ShortcutParser.parse("F16"), .default)
        XCTAssertEqual(try ShortcutParser.parse("cmd+shift+d"), key(kVK_ANSI_D, cmdKey | shiftKey))
        XCTAssertEqual(try ShortcutParser.parse("ctrl+opt+r"), key(kVK_ANSI_R, controlKey | optionKey))
        XCTAssertEqual(try ShortcutParser.parse("⌘⇧D"), key(kVK_ANSI_D, cmdKey | shiftKey))
    }

    func testModifierSpellingsAndCaseAreEquivalent() throws {
        let expected = key(kVK_ANSI_K, cmdKey | optionKey | controlKey | shiftKey)
        for text in ["cmd+opt+ctrl+shift+k", "Command+Option+Control+Shift+K", "CMD+ALT+CTRL+SHIFT+k",
                     "⌘⌥⌃⇧K", "⌘+⌥+⌃+⇧+k", "shift + ctrl + alt + cmd + K", "  cmd+opt+ctrl+shift+k  "] {
            XCTAssertEqual(try ShortcutParser.parse(text), expected, text)
        }
    }

    func testEveryNamedKeyParses() throws {
        for number in 1...20 {
            let parsed = try XCTUnwrap(ShortcutParser.parse("F\(number)"))
            XCTAssertEqual(parsed.modifiers, 0)
            XCTAssertEqual(ShortcutParser.format(parsed), "f\(number)")
        }
        let named: [(String, Int)] = [
            ("space", kVK_Space), ("return", kVK_Return), ("tab", kVK_Tab), ("esc", kVK_Escape),
            ("delete", kVK_Delete), ("left", kVK_LeftArrow), ("right", kVK_RightArrow), ("up", kVK_UpArrow),
            ("down", kVK_DownArrow), ("home", kVK_Home), ("end", kVK_End), ("pageup", kVK_PageUp),
            ("pagedown", kVK_PageDown), ("a", kVK_ANSI_A), ("z", kVK_ANSI_Z), ("0", kVK_ANSI_0), ("9", kVK_ANSI_9),
        ]
        for (name, code) in named {
            XCTAssertEqual(try ShortcutParser.parse("ctrl+opt+\(name)"), key(code, controlKey | optionKey), name)
        }
        // Common alternative spellings.
        XCTAssertEqual(try ShortcutParser.parse("cmd+enter"), key(kVK_Return, cmdKey))
        XCTAssertEqual(try ShortcutParser.parse("cmd+escape"), key(kVK_Escape, cmdKey))
        XCTAssertEqual(try ShortcutParser.parse("cmd+page up"), key(kVK_PageUp, cmdKey))
        XCTAssertEqual(try ShortcutParser.parse("cmd+←"), key(kVK_LeftArrow, cmdKey))
    }

    func testCanonicalFormRoundTrips() throws {
        XCTAssertEqual(ShortcutParser.format(.default), "f16")
        XCTAssertEqual(ShortcutParser.format(key(kVK_ANSI_D, cmdKey | shiftKey)), "cmd+shift+d")
        XCTAssertEqual(ShortcutParser.format(key(kVK_ANSI_R, controlKey | optionKey)), "ctrl+opt+r")
        XCTAssertEqual(ShortcutParser.format(key(kVK_ANSI_K, cmdKey | optionKey | controlKey | shiftKey)),
                       "cmd+ctrl+opt+shift+k")
        let samples = [
            HotkeyConfig.default, key(kVK_ANSI_D, cmdKey | shiftKey), key(kVK_F13, shiftKey),
            key(kVK_Space, controlKey | optionKey), key(kVK_PageDown, cmdKey | controlKey),
            key(kVK_ANSI_Minus, cmdKey | optionKey),   // no name: prints as key<code>
        ]
        for shortcut in samples {
            let text = ShortcutParser.format(shortcut)
            XCTAssertEqual(try ShortcutParser.parse(text), shortcut, text)
        }
        // What Settings shows parses back too. Letters and punctuation show
        // the current keyboard layout's character, so check named keys only.
        for shortcut in [HotkeyConfig.default, key(kVK_F13, shiftKey), key(kVK_Space, controlKey | optionKey),
                         key(kVK_PageDown, cmdKey | controlKey), key(kVK_Escape, cmdKey | optionKey)] {
            XCTAssertEqual(try ShortcutParser.parse(shortcut.display), shortcut, shortcut.display)
        }
        XCTAssertEqual(ShortcutParser.format(key(kVK_ANSI_Minus, cmdKey | optionKey)), "cmd+opt+key\(kVK_ANSI_Minus)")
    }

    func testDisplayUsesTheMacSymbols() {
        XCTAssertEqual(HotkeyConfig.default.display, "F16")
        XCTAssertEqual(key(kVK_F5, cmdKey | shiftKey).display, "⇧⌘F5")
    }

    func testNoneAndOffClearTheSlot() throws {
        for text in ["none", "off", "NONE", " Off "] {
            XCTAssertNil(try ShortcutParser.parse(text), text)
        }
    }

    func testPlainTypingKeysNeedACommandStyleModifier() {
        for text in ["d", "shift+d", "space", "5", "return"] {
            guard case .refused(.needsModifier, let shown)? = failure(text) else {
                XCTFail("\(text) should need a modifier")
                continue
            }
            XCTAssertTrue(failure(text)?.message.contains(shown) == true)
        }
        XCTAssertNoThrow(try ShortcutParser.parse("shift+f13"), "function keys work with or without shift")
        XCTAssertEqual(failure("d")?.message.contains("would stop you typing it"), true)
    }

    func testStandardMacShortcutsAreRefused() {
        for text in ["cmd+c", "cmd+v", "cmd+q", "cmd+space", "cmd+tab", "cmd+shift+z"] {
            guard case .refused(.systemShortcut, _)? = failure(text) else {
                XCTFail("\(text) should be refused as a macOS shortcut")
                continue
            }
        }
        XCTAssertEqual(failure("cmd+c")?.message, "cmd+c is a standard macOS shortcut. Pick another.")
        XCTAssertNoThrow(try ShortcutParser.parse("cmd+opt+c"), "with another modifier it is free")
    }

    func testMalformedInputExplainsWhatIsWrong() {
        XCTAssertEqual(failure(""), .empty)
        XCTAssertEqual(failure("   "), .empty)
        XCTAssertEqual(failure("cmd+shift"), .missingKey)
        XCTAssertEqual(failure("cmd+"), .missingKey)
        XCTAssertEqual(failure("hyper+d"), .unknownModifier("hyper"))
        XCTAssertEqual(failure("cmd+d+e"), .unknownModifier("d"), "only the last part is the key")
        XCTAssertEqual(failure("cmd+f21"), .unknownKey("f21"))
        XCTAssertEqual(failure("ctrl+opt+key999"), .unknownKey("key999"))
        for failure in [ShortcutParser.Failure.empty, .missingKey, .unknownModifier("x"), .unknownKey("y"),
                        .refused(.needsModifier, shortcut: "d"), .refused(.systemShortcut, shortcut: "cmd+c")] {
            XCTAssertFalse(failure.message.isEmpty)
            XCTAssertTrue(failure.message.hasSuffix("."), failure.message)
        }
    }

    // MARK: - Special keys (#6)

    func testSpecialKeysParseByName() throws {
        XCTAssertEqual(try ShortcutParser.parse("mic"), .special(.mic))
        XCTAssertEqual(try ShortcutParser.parse("dnd"), .special(.doNotDisturb))
        XCTAssertEqual(try ShortcutParser.parse("spotlight"), .special(.spotlight))
        for text in ["MIC", "microphone", "Mic key", " mic_key ", "Do Not Disturb", "do-not-disturb key", "Spotlight key"] {
            let parsed = try XCTUnwrap(ShortcutParser.parse(text), text)
            XCTAssertNotNil(parsed.special, text)
            XCTAssertEqual(parsed.modifiers, 0, text)
        }
        XCTAssertNil(MacroBindings.problem(with: try XCTUnwrap(ShortcutParser.parse("mic"))), "one key on its own is fine")
    }

    func testSpecialKeysPrintTheirNameAndRoundTrip() throws {
        XCTAssertEqual(ShortcutParser.format(.special(.mic)), "mic")
        XCTAssertEqual(ShortcutParser.format(.special(.doNotDisturb, keyCode: UInt32(kVK_F18))), "dnd",
                       "never the F-key behind it")
        for key in SpecialKey.allCases {
            let shortcut = HotkeyConfig.special(key, keyCode: UInt32(kVK_F19))
            XCTAssertEqual(try ShortcutParser.parse(ShortcutParser.format(shortcut)), shortcut)
            XCTAssertEqual(try ShortcutParser.parse(key.titleKey), shortcut, "what Settings shows in English parses back")
        }
        XCTAssertNotEqual(try ShortcutParser.parse("mic"), key(kVK_F20), "a special key is not the F-key behind it")
    }

    func testSpecialKeysTakeNoModifiers() {
        XCTAssertEqual(failure("cmd+mic"), .specialKeyWithModifiers("mic"))
        XCTAssertEqual(failure("shift+spotlight"), .specialKeyWithModifiers("spotlight"))
        XCTAssertEqual(failure("⌥dnd"), .specialKeyWithModifiers("dnd"))
        XCTAssertEqual(failure("cmd+mic")?.message, "mic is a one-press key. Type it on its own, without cmd, opt, ctrl or shift.")
        XCTAssertTrue(failure("cmd+f21")?.message.contains("mic, dnd or spotlight") == true, "the unknown-key help names them")
    }
}
