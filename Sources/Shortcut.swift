import AppKit
import Carbon.HIToolbox

struct Hot { let name: String, code: Int, mods: Int }
let hots = [Hot(name: "⌥N", code: kVK_ANSI_N, mods: optionKey), Hot(name: "⌃⌥N", code: kVK_ANSI_N, mods: optionKey | controlKey), Hot(name: "⌘⇧Space", code: kVK_Space, mods: cmdKey | shiftKey)]

/// A shortcut you recorded yourself. Kept next to the index.
enum Shortcut {
    private static let file = "shortcut.json"
    static func load() -> Hot? {
        guard let d = Prefs.read(file), let o = try? JSONDecoder().decode([String: Int].self, from: d), let c = o["code"], let m = o["mods"], problem(c, m, system: []) == nil else { return nil }
        return Hot(name: name(c, m), code: c, mods: m)
    }
    static func save(_ h: Hot?) { Prefs.write(h.flatMap { try? JSONEncoder().encode(["code": $0.code, "mods": $0.mods]) }, file) }
    static func mods(_ f: NSEvent.ModifierFlags) -> Int { (f.contains(.control) ? controlKey : 0) | (f.contains(.option) ? optionKey : 0) | (f.contains(.shift) ? shiftKey : 0) | (f.contains(.command) ? cmdKey : 0) }

    private static let functions = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
    private static let named = [kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟"]
    static func name(_ code: Int, _ mods: Int) -> String {
        (mods & controlKey != 0 ? "⌃" : "") + (mods & optionKey != 0 ? "⌥" : "") + (mods & shiftKey != 0 ? "⇧" : "") + (mods & cmdKey != 0 ? "⌘" : "") + key(code)
    }
    /// What is printed on the key. Uses the Latin layout, because a Chinese input method has none of its own.
    private static func key(_ code: Int) -> String {
        if let n = named[code] { return n }
        if let i = functions.firstIndex(of: code) { return "F\(i + 1)" }
        guard let s = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(), let p = TISGetInputSourceProperty(s, kTISPropertyUnicodeKeyLayoutData) else { return "Key \(code)" }
        let d = Unmanaged<CFData>.fromOpaque(p).takeUnretainedValue() as Data
        var dead: UInt32 = 0, n = 0, out = [UniChar](repeating: 0, count: 4)
        d.withUnsafeBytes { _ = UCKeyTranslate($0.bindMemory(to: UCKeyboardLayout.self).baseAddress!, UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &n, &out) }
        let t = String(utf16CodeUnits: out, count: n).trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)).uppercased()
        return t.isEmpty ? "Key \(code)" : t
    }

    /// Shortcuts macOS itself is using now.
    static func system() -> [(Int, Int)] {
        var a: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&a) == noErr, let l = a?.takeRetainedValue() as? [[String: Any]] else { return [] }
        return l.compactMap { d in
            guard d[kHISymbolicHotKeyEnabled as String] as? Bool == true, let c = d[kHISymbolicHotKeyCode as String] as? Int, let m = d[kHISymbolicHotKeyModifiers as String] as? Int, c < 128 else { return nil }
            // Arrows and function keys always carry the fn flag; for any other key it means fn has to be held
            return m & 0x20000 != 0 && named[c] == nil && !functions.contains(c) ? nil : (c, m & 0x1F00)
        }
    }
    /// Why this combination would be a bad choice, or nil if it is fine.
    static func problem(_ code: Int, _ mods: Int, system: [(Int, Int)]) -> String? {
        let n = name(code, mods)
        if mods & (cmdKey | optionKey | controlKey) == 0 && !functions.contains(code) { return L("Add ⌘, ⌥ or ⌃, or \(n) could no longer be typed", "请加上 ⌘、⌥ 或 ⌃，不然 \(n) 就打不出来了") }
        if system.contains(where: { $0.0 == code && $0.1 == mods }) { return L("macOS already uses \(n)", "macOS 已经在用 \(n)") }
        // One with ⌘ alone would stop working in every other app
        if mods == cmdKey && !functions.contains(code) { return L("Apps use \(n) themselves. Add ⌥, ⌃ or ⇧", "很多软件自己要用 \(n)，请再加上 ⌥、⌃ 或 ⇧") }
        return nil
    }
}
