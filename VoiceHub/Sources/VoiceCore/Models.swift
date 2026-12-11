import Carbon
import Foundation

/// User-configurable global hotkey (Carbon `RegisterEventHotKey` — no
/// Accessibility permission needed). Persisted as keyCode + Carbon modifier
/// mask. Default is F16 (the historical VoiceHub dictation key).
///
/// A special top-row key (#6) is `special`, with no modifiers. Its `keyCode`
/// is the F13–F20 key it was last mapped to, only for registering; two
/// shortcuts with the same special key are the same shortcut, whichever
/// F-key is behind it.
struct HotkeyConfig: Hashable {
    var keyCode: UInt32
    var modifiers: UInt32  // Carbon mask: cmdKey | optionKey | controlKey | shiftKey
    var special: SpecialKey? = nil

    static let `default` = HotkeyConfig(keyCode: UInt32(kVK_F16), modifiers: 0)

    /// A special key. `keyCode` is where it is mapped now; until it is mapped,
    /// the first F-key Voice Hub would try (an older build reading the saved
    /// shortcut then sees a function key, never a typing key).
    static func special(_ key: SpecialKey,
                        keyCode: UInt32 = MappingFunctionKey.searchOrder[0].carbonKeyCode) -> HotkeyConfig {
        HotkeyConfig(keyCode: keyCode, modifiers: 0, special: key)
    }

    static func == (lhs: HotkeyConfig, rhs: HotkeyConfig) -> Bool {
        if lhs.special != nil || rhs.special != nil { return lhs.special == rhs.special }
        return lhs.keyCode == rhs.keyCode && lhs.modifiers == rhs.modifiers
    }

    func hash(into hasher: inout Hasher) {
        if let special {
            hasher.combine(special)
        } else {
            hasher.combine(keyCode)
            hasher.combine(modifiers)
        }
    }

    /// Human-readable label, e.g. "F16", "⌘⇧D", "Mic key" (never the F-key
    /// behind a special key).
    var display: String {
        if let special { return L(special.titleKey) }
        var prefix = ""
        if modifiers & UInt32(controlKey) != 0 { prefix += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { prefix += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { prefix += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { prefix += "⌘" }
        return prefix + KeyNames.name(for: keyCode)
    }
}

enum KeyNames {
    /// Best-effort human name for a virtual key code.
    static func name(for keyCode: UInt32) -> String {
        if let special = specials[Int(keyCode)] { return special }
        // Fall back to the character the key produces in the current layout.
        if let ch = character(for: keyCode) { return ch.uppercased() }
        return "Key \(keyCode)"
    }

    private static let specials: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5",
        kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10",
        kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14",
        kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18",
        kVK_F19: "F19", kVK_F20: "F20",
        kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab",
        kVK_Escape: "Esc", kVK_Delete: "Delete", kVK_ForwardDelete: "Fwd Del",
        kVK_Home: "Home", kVK_End: "End", kVK_PageUp: "Page Up",
        kVK_PageDown: "Page Down", kVK_LeftArrow: "←", kVK_RightArrow: "→",
        kVK_UpArrow: "↑", kVK_DownArrow: "↓",
    ]

    /// Translate a virtual key code to the character it produces, via the
    /// active keyboard layout (so a French AZERTY shows "A" where US shows "Q").
    private static func character(for keyCode: UInt32) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let layoutData = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(layoutData).takeUnretainedValue() as Data
        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = data.withUnsafeBytes { raw -> OSStatus in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else {
                return -1
            }
            return UCKeyTranslate(
                ptr, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0,
                UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                &deadKeyState, chars.count, &length, &chars
            )
        }
        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: chars, count: length)
    }
}
