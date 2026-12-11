import Carbon
import Foundation

/// Parses and formats shortcuts typed as text, for
/// `voice-hub settings set shortcuts.<action>.<n> <value>`: "F16",
/// "cmd+shift+d", "ctrl+opt+r", "⌘⇧D", a special top-row key ("mic", "dnd",
/// "spotlight", #6), or "none"/"off" to clear the slot.
///
/// Pure (no registration, no UI), so it is unit-tested. Refusals reuse the
/// rule the Settings › Macros recorder applies (`MacroBindings.problem(with:)`),
/// so the command line can never assign a shortcut the Settings pane refuses.
/// Letters and digits are the US key positions, as Carbon key codes are.
enum ShortcutParser {
    /// Why a typed shortcut was not accepted. `message` is plain English for
    /// the person or agent who typed it.
    enum Failure: Error, Equatable {
        case empty
        case unknownModifier(String)
        case unknownKey(String)
        case missingKey
        case refused(MacroShortcutProblem, shortcut: String)
        /// A special key with modifiers: it is one key on its own.
        case specialKeyWithModifiers(String)

        var message: String {
            switch self {
            case .empty:
                return "Type a shortcut such as F16 or cmd+shift+d, or none to clear it."
            case .unknownModifier(let token):
                return "“\(token)” is not a modifier. Put cmd, opt, ctrl or shift before the key, for example cmd+shift+d."
            case .unknownKey(let token):
                return "“\(token)” is not a key Voice Hub knows. Use F1–F20, A–Z, 0–9, space, return, tab, esc, delete, an arrow (left, right, up, down), home, end, pageup or pagedown, or a special key: mic, dnd or spotlight."
            case .missingKey:
                return "The shortcut needs a key after the modifiers, for example cmd+shift+d."
            case .refused(.needsModifier, let shortcut):
                return "\(shortcut) is a plain typing key, so it would stop you typing it. Add cmd, opt or ctrl (for example cmd+shift+d), or use a function key such as F16."
            case .refused(.systemShortcut, let shortcut):
                return "\(shortcut) is a standard macOS shortcut. Pick another."
            case .specialKeyWithModifiers(let name):
                return "\(name) is a one-press key. Type it on its own, without cmd, opt, ctrl or shift."
            }
        }
    }

    /// Typed examples, for help text and error details.
    static let examples = ["F16", "cmd+shift+d", "ctrl+opt+r", "none"]

    /// Words that clear a slot.
    static let clearWords: Set<String> = ["none", "off"]

    /// The shortcut `text` names, or nil for "none"/"off" (clear the slot).
    /// Case-insensitive; modifiers joined by "+", the key last.
    static func parse(_ text: String) throws -> HotkeyConfig? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.empty }
        if clearWords.contains(trimmed.lowercased()) { return nil }

        // Modifier symbols may be written without "+" ("⌘⇧D"): give each one
        // its own token before splitting.
        var spaced = ""
        for character in trimmed {
            if let word = symbolModifiers[character] { spaced += "+\(word)+" } else { spaced.append(character) }
        }
        let tokens = spaced.split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
        guard let last = tokens.last else { throw Failure.empty }

        var modifiers: UInt32 = 0
        for token in tokens.dropLast() {
            guard let mask = modifierWords[token] else { throw Failure.unknownModifier(token) }
            modifiers |= UInt32(mask)
        }
        if modifierWords[last] != nil { throw Failure.missingKey }
        if let special = SpecialKey.named(last) {
            guard modifiers == 0 else { throw Failure.specialKeyWithModifiers(special.rawValue) }
            return .special(special)
        }
        guard let keyCode = keyCode(named: last) else { throw Failure.unknownKey(last) }

        let shortcut = HotkeyConfig(keyCode: keyCode, modifiers: modifiers)
        if let problem = MacroBindings.problem(with: shortcut) {
            throw Failure.refused(problem, shortcut: format(shortcut))
        }
        return shortcut
    }

    /// Canonical ASCII form, e.g. "cmd+shift+d", "ctrl+opt+r", "f16", "mic".
    /// Always parses back to the same shortcut (unnamed keys print as
    /// "key<code>").
    static func format(_ shortcut: HotkeyConfig) -> String {
        if let special = shortcut.special { return special.rawValue }
        var parts: [String] = []
        if shortcut.modifiers & UInt32(cmdKey) != 0 { parts.append("cmd") }
        if shortcut.modifiers & UInt32(controlKey) != 0 { parts.append("ctrl") }
        if shortcut.modifiers & UInt32(optionKey) != 0 { parts.append("opt") }
        if shortcut.modifiers & UInt32(shiftKey) != 0 { parts.append("shift") }
        parts.append(keyName(for: shortcut.keyCode))
        return parts.joined(separator: "+")
    }

    /// Canonical name of one key code: "f16", "d", "5", "pageup", "key27".
    static func keyName(for keyCode: UInt32) -> String {
        if let name = namesByCode[Int(keyCode)] { return name }
        return "key\(keyCode)"
    }

    // MARK: - Tables

    private static let symbolModifiers: [Character: String] = [
        "⌘": "cmd", "⌥": "opt", "⌃": "ctrl", "⇧": "shift",
    ]

    private static let modifierWords: [String: Int] = [
        "cmd": cmdKey, "command": cmdKey,
        "opt": optionKey, "option": optionKey, "alt": optionKey,
        "ctrl": controlKey, "control": controlKey,
        "shift": shiftKey,
    ]

    private static let functionKeys = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ]

    private static let letterKeys: [(String, Int)] = [
        ("a", kVK_ANSI_A), ("b", kVK_ANSI_B), ("c", kVK_ANSI_C), ("d", kVK_ANSI_D), ("e", kVK_ANSI_E),
        ("f", kVK_ANSI_F), ("g", kVK_ANSI_G), ("h", kVK_ANSI_H), ("i", kVK_ANSI_I), ("j", kVK_ANSI_J),
        ("k", kVK_ANSI_K), ("l", kVK_ANSI_L), ("m", kVK_ANSI_M), ("n", kVK_ANSI_N), ("o", kVK_ANSI_O),
        ("p", kVK_ANSI_P), ("q", kVK_ANSI_Q), ("r", kVK_ANSI_R), ("s", kVK_ANSI_S), ("t", kVK_ANSI_T),
        ("u", kVK_ANSI_U), ("v", kVK_ANSI_V), ("w", kVK_ANSI_W), ("x", kVK_ANSI_X), ("y", kVK_ANSI_Y),
        ("z", kVK_ANSI_Z),
    ]

    private static let digitKeys: [(String, Int)] = [
        ("0", kVK_ANSI_0), ("1", kVK_ANSI_1), ("2", kVK_ANSI_2), ("3", kVK_ANSI_3), ("4", kVK_ANSI_4),
        ("5", kVK_ANSI_5), ("6", kVK_ANSI_6), ("7", kVK_ANSI_7), ("8", kVK_ANSI_8), ("9", kVK_ANSI_9),
    ]

    private static let namedKeys: [(String, Int)] = [
        ("space", kVK_Space), ("return", kVK_Return), ("tab", kVK_Tab), ("esc", kVK_Escape),
        ("delete", kVK_Delete), ("left", kVK_LeftArrow), ("right", kVK_RightArrow),
        ("up", kVK_UpArrow), ("down", kVK_DownArrow), ("home", kVK_Home), ("end", kVK_End),
        ("pageup", kVK_PageUp), ("pagedown", kVK_PageDown),
    ]

    /// Other spellings people type for the named keys.
    private static let keyAliases: [String: String] = [
        "enter": "return", "escape": "esc", "backspace": "delete", "spacebar": "space",
        "leftarrow": "left", "rightarrow": "right", "uparrow": "up", "downarrow": "down",
        "←": "left", "→": "right", "↑": "up", "↓": "down", "pgup": "pageup", "pgdn": "pagedown",
    ]

    private static let codesByName: [String: Int] = {
        var table: [String: Int] = [:]
        for (index, code) in functionKeys.enumerated() { table["f\(index + 1)"] = code }
        for (name, code) in letterKeys + digitKeys + namedKeys { table[name] = code }
        return table
    }()

    private static let namesByCode: [Int: String] = {
        var table: [Int: String] = [:]
        for (name, code) in codesByName { table[code] = name }
        return table
    }()

    private static func keyCode(named token: String) -> UInt32? {
        // "page up", "page_up" and "page-up" all mean pageup.
        let squashed = token.filter { !" _-".contains($0) }
        let name = keyAliases[squashed] ?? squashed
        if let code = codesByName[name] { return UInt32(code) }
        // Round trip for keys recorded in Settings that have no name here.
        if name.hasPrefix("key"), let raw = UInt32(name.dropFirst(3)), raw <= 127 { return raw }
        return nil
    }
}
