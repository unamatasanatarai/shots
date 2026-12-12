import Carbon
import Cocoa

public enum KeyCodes {
    // MARK: - Modifier Conversions

    /// One shortcut modifier: its Carbon bit, Cocoa flag and menu symbol
    struct Modifier {
        let carbon: UInt32
        let cocoa: NSEvent.ModifierFlags
        let symbol: String
    }

    /// The shortcut modifiers in display order (⌃⌥⇧⌘)
    static let modifierTable: [Modifier] = [
        Modifier(carbon: UInt32(controlKey), cocoa: .control, symbol: "⌃"),
        Modifier(carbon: UInt32(optionKey), cocoa: .option, symbol: "⌥"),
        Modifier(carbon: UInt32(shiftKey), cocoa: .shift, symbol: "⇧"),
        Modifier(carbon: UInt32(cmdKey), cocoa: .command, symbol: "⌘")
    ]

    static func modifiers(inCarbon carbonMods: UInt32) -> [Modifier] {
        modifierTable.filter { (carbonMods & $0.carbon) != 0 }
    }

    static func modifiers(inCocoa cocoaFlags: NSEvent.ModifierFlags) -> [Modifier] {
        modifierTable.filter { cocoaFlags.contains($0.cocoa) }
    }

    public static func carbonModifiers(from cocoaFlags: NSEvent.ModifierFlags) -> UInt32 {
        modifiers(inCocoa: cocoaFlags).reduce(0) { $0 | $1.carbon }
    }

    public static func cocoaModifiers(from carbonMods: UInt32) -> NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(modifiers(inCarbon: carbonMods).map(\.cocoa))
    }

    public static func modifierSymbols(carbonMods: UInt32) -> String {
        modifiers(inCarbon: carbonMods).map(\.symbol).joined()
    }

    public static func modifierSymbols(cocoaFlags: NSEvent.ModifierFlags) -> String {
        modifiers(inCocoa: cocoaFlags).map(\.symbol).joined()
    }

    public static let noKey: UInt16 = 0xFFFF

    /// Virtual key codes of the true function keys F1–F20 (not arrows, Home/End, Page Up/Down or Help)
    public static let functionKeyCodes: Set<UInt16> = Set([
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ].map { UInt16($0) })

    public static func isFunctionKey(_ keyCode: UInt16) -> Bool {
        functionKeyCodes.contains(keyCode)
    }

    /// A shortcut is usable when it has a key plus at least one modifier, or is a bare F-key.
    /// The Preferences recorder accepts exactly these combinations.
    public static func isShortcutAssigned(keyCode: UInt16, carbonMods: UInt32) -> Bool {
        return keyCode != noKey && (carbonMods != 0 || isFunctionKey(keyCode))
    }

    /// Whether the shortcut recorder should accept this key event as a new shortcut
    public static func isRecordableShortcut(keyCode: UInt16, carbonMods: UInt32) -> Bool {
        isShortcutAssigned(keyCode: keyCode, carbonMods: carbonMods)
    }

    public static func shortcutString(keyCode: UInt16, carbonMods: UInt32) -> String {
        guard isShortcutAssigned(keyCode: keyCode, carbonMods: carbonMods) else {
            return "None"
        }
        let mods = modifierSymbols(carbonMods: carbonMods)
        let key = keyName(for: keyCode)
        return mods + key
    }

    // MARK: - Key Names

    /// Display name of each known virtual key code
    static let keyNames: [Int: String] = [
        // ANSI Letters
        kVK_ANSI_A: "A",
        kVK_ANSI_B: "B",
        kVK_ANSI_C: "C",
        kVK_ANSI_D: "D",
        kVK_ANSI_E: "E",
        kVK_ANSI_F: "F",
        kVK_ANSI_G: "G",
        kVK_ANSI_H: "H",
        kVK_ANSI_I: "I",
        kVK_ANSI_J: "J",
        kVK_ANSI_K: "K",
        kVK_ANSI_L: "L",
        kVK_ANSI_M: "M",
        kVK_ANSI_N: "N",
        kVK_ANSI_O: "O",
        kVK_ANSI_P: "P",
        kVK_ANSI_Q: "Q",
        kVK_ANSI_R: "R",
        kVK_ANSI_S: "S",
        kVK_ANSI_T: "T",
        kVK_ANSI_U: "U",
        kVK_ANSI_V: "V",
        kVK_ANSI_W: "W",
        kVK_ANSI_X: "X",
        kVK_ANSI_Y: "Y",
        kVK_ANSI_Z: "Z",

        // ANSI Numbers
        kVK_ANSI_0: "0",
        kVK_ANSI_1: "1",
        kVK_ANSI_2: "2",
        kVK_ANSI_3: "3",
        kVK_ANSI_4: "4",
        kVK_ANSI_5: "5",
        kVK_ANSI_6: "6",
        kVK_ANSI_7: "7",
        kVK_ANSI_8: "8",
        kVK_ANSI_9: "9",

        // Symbols
        kVK_ANSI_Equal: "=",
        kVK_ANSI_Minus: "-",
        kVK_ANSI_RightBracket: "]",
        kVK_ANSI_LeftBracket: "[",
        kVK_ANSI_Quote: "'",
        kVK_ANSI_Semicolon: ";",
        kVK_ANSI_Backslash: "\\",
        kVK_ANSI_Comma: ",",
        kVK_ANSI_Slash: "/",
        kVK_ANSI_Period: ".",
        kVK_ANSI_Grave: "`",

        // Keypad
        kVK_ANSI_KeypadDecimal: "Num .",
        kVK_ANSI_KeypadMultiply: "Num *",
        kVK_ANSI_KeypadPlus: "Num +",
        kVK_ANSI_KeypadClear: "Num Clear",
        kVK_ANSI_KeypadDivide: "Num /",
        kVK_ANSI_KeypadEnter: "Num Enter",
        kVK_ANSI_KeypadMinus: "Num -",
        kVK_ANSI_KeypadEquals: "Num =",
        kVK_ANSI_Keypad0: "Num 0",
        kVK_ANSI_Keypad1: "Num 1",
        kVK_ANSI_Keypad2: "Num 2",
        kVK_ANSI_Keypad3: "Num 3",
        kVK_ANSI_Keypad4: "Num 4",
        kVK_ANSI_Keypad5: "Num 5",
        kVK_ANSI_Keypad6: "Num 6",
        kVK_ANSI_Keypad7: "Num 7",
        kVK_ANSI_Keypad8: "Num 8",
        kVK_ANSI_Keypad9: "Num 9",

        // Control / Navigation
        kVK_Return: "↩",
        kVK_Tab: "⇥",
        kVK_Space: "Space",
        kVK_Delete: "⌫",
        kVK_Escape: "⎋",
        kVK_ForwardDelete: "⌦",
        kVK_Home: "Home",
        kVK_End: "End",
        kVK_PageUp: "⇞",
        kVK_PageDown: "⇟",
        kVK_LeftArrow: "←",
        kVK_RightArrow: "→",
        kVK_DownArrow: "↓",
        kVK_UpArrow: "↑",

        // Function keys
        kVK_F1: "F1",
        kVK_F2: "F2",
        kVK_F3: "F3",
        kVK_F4: "F4",
        kVK_F5: "F5",
        kVK_F6: "F6",
        kVK_F7: "F7",
        kVK_F8: "F8",
        kVK_F9: "F9",
        kVK_F10: "F10",
        kVK_F11: "F11",
        kVK_F12: "F12",
        kVK_F13: "F13",
        kVK_F14: "F14",
        kVK_F15: "F15",
        kVK_F16: "F16",
        kVK_F17: "F17",
        kVK_F18: "F18",
        kVK_F19: "F19",
        kVK_F20: "F20"
    ]

    public static func keyName(for keyCode: UInt16) -> String {
        keyNames[Int(keyCode)] ?? "Key(\(keyCode))"
    }

    // MARK: - Menu Key Equivalents

    /// NSMenuItem keyEquivalent of each supported virtual key code (letters are lowercase)
    static let keyEquivalents: [Int: String] = [
        // ANSI Letters (lowercase for NSMenuItem keyEquivalent)
        kVK_ANSI_A: "a",
        kVK_ANSI_B: "b",
        kVK_ANSI_C: "c",
        kVK_ANSI_D: "d",
        kVK_ANSI_E: "e",
        kVK_ANSI_F: "f",
        kVK_ANSI_G: "g",
        kVK_ANSI_H: "h",
        kVK_ANSI_I: "i",
        kVK_ANSI_J: "j",
        kVK_ANSI_K: "k",
        kVK_ANSI_L: "l",
        kVK_ANSI_M: "m",
        kVK_ANSI_N: "n",
        kVK_ANSI_O: "o",
        kVK_ANSI_P: "p",
        kVK_ANSI_Q: "q",
        kVK_ANSI_R: "r",
        kVK_ANSI_S: "s",
        kVK_ANSI_T: "t",
        kVK_ANSI_U: "u",
        kVK_ANSI_V: "v",
        kVK_ANSI_W: "w",
        kVK_ANSI_X: "x",
        kVK_ANSI_Y: "y",
        kVK_ANSI_Z: "z",

        // ANSI Numbers
        kVK_ANSI_0: "0",
        kVK_ANSI_1: "1",
        kVK_ANSI_2: "2",
        kVK_ANSI_3: "3",
        kVK_ANSI_4: "4",
        kVK_ANSI_5: "5",
        kVK_ANSI_6: "6",
        kVK_ANSI_7: "7",
        kVK_ANSI_8: "8",
        kVK_ANSI_9: "9",

        // Symbols
        kVK_ANSI_Equal: "=",
        kVK_ANSI_Minus: "-",
        kVK_ANSI_RightBracket: "]",
        kVK_ANSI_LeftBracket: "[",
        kVK_ANSI_Quote: "'",
        kVK_ANSI_Semicolon: ";",
        kVK_ANSI_Backslash: "\\",
        kVK_ANSI_Comma: ",",
        kVK_ANSI_Slash: "/",
        kVK_ANSI_Period: ".",
        kVK_ANSI_Grave: "`",

        // Control / Navigation
        kVK_Return: "\r",
        kVK_Tab: "\t",
        kVK_Space: " ",
        kVK_Delete: deleteEquivalent,
        kVK_ForwardDelete: forwardDeleteEquivalent,
        kVK_Escape: escapeEquivalent,

        // Function keys F1...F12
        kVK_F1: f1Equivalent,
        kVK_F2: f2Equivalent,
        kVK_F3: f3Equivalent,
        kVK_F4: f4Equivalent,
        kVK_F5: f5Equivalent,
        kVK_F6: f6Equivalent,
        kVK_F7: f7Equivalent,
        kVK_F8: f8Equivalent,
        kVK_F9: f9Equivalent,
        kVK_F10: f10Equivalent,
        kVK_F11: f11Equivalent,
        kVK_F12: f12Equivalent
    ]

    public static func keyEquivalent(for keyCode: UInt16) -> String {
        keyEquivalents[Int(keyCode)] ?? ""
    }

    private static let deleteEquivalent = String(utf16CodeUnits: [UInt16(NSBackspaceCharacter)], count: 1)
    private static let forwardDeleteEquivalent = String(utf16CodeUnits: [UInt16(NSDeleteCharacter)], count: 1)
    private static let escapeEquivalent = "\u{1b}"
    private static let f1Equivalent = String(utf16CodeUnits: [UInt16(NSF1FunctionKey)], count: 1)
    private static let f2Equivalent = String(utf16CodeUnits: [UInt16(NSF2FunctionKey)], count: 1)
    private static let f3Equivalent = String(utf16CodeUnits: [UInt16(NSF3FunctionKey)], count: 1)
    private static let f4Equivalent = String(utf16CodeUnits: [UInt16(NSF4FunctionKey)], count: 1)
    private static let f5Equivalent = String(utf16CodeUnits: [UInt16(NSF5FunctionKey)], count: 1)
    private static let f6Equivalent = String(utf16CodeUnits: [UInt16(NSF6FunctionKey)], count: 1)
    private static let f7Equivalent = String(utf16CodeUnits: [UInt16(NSF7FunctionKey)], count: 1)
    private static let f8Equivalent = String(utf16CodeUnits: [UInt16(NSF8FunctionKey)], count: 1)
    private static let f9Equivalent = String(utf16CodeUnits: [UInt16(NSF9FunctionKey)], count: 1)
    private static let f10Equivalent = String(utf16CodeUnits: [UInt16(NSF10FunctionKey)], count: 1)
    private static let f11Equivalent = String(utf16CodeUnits: [UInt16(NSF11FunctionKey)], count: 1)
    private static let f12Equivalent = String(utf16CodeUnits: [UInt16(NSF12FunctionKey)], count: 1)
}
