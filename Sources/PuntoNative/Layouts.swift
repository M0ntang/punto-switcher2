import AppKit
import Carbon

final class Layouts {
    static func property(_ source: TISInputSource, _ key: CFString) -> String? {
        guard let ptr = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }
    static var all: [TISInputSource] {
        guard let list = TISCreateInputSourceList([kTISPropertyInputSourceType!: kTISTypeKeyboardLayout!] as CFDictionary, false)?.takeRetainedValue() as NSArray? else { return [] }
        return list.compactMap { $0 as! TISInputSource? }
    }
    static var currentID: String {
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return "" }
        return property(current, kTISPropertyInputSourceID) ?? ""
    }
    static var isSystemCapsLockSwitchEnabled: Bool {
        guard let num = CFPreferencesCopyAppValue("TISRomanSwitchState" as CFString, kCFPreferencesAnyApplication) as? NSNumber else {
            return false
        }
        return num.intValue != 0
    }
    private static var sourceCache: [String: TISInputSource] = [:]
    static func invalidateCache() {
        sourceCache.removeAll()
        keyMaps.removeAll()
    }
    static func source(forID id: String) -> TISInputSource? {
        if let cached = sourceCache[id] { return cached }
        if let found = all.first(where: { property($0, kTISPropertyInputSourceID) == id }) {
            sourceCache[id] = found
            return found
        }
        return nil
    }
    static func select(_ id: String) -> Bool {
        if let source = source(forID: id), TISSelectInputSource(source) == noErr {
            return true
        }
        invalidateCache()
        guard let source = source(forID: id) else { return false }
        return TISSelectInputSource(source) == noErr
    }
    static func fallbackID(for configured: String, isRussian: Bool) -> String? {
        if source(forID: configured) != nil { return nil }
        let installed = all.compactMap { property($0, kTISPropertyInputSourceID) }
        if isRussian {
            for preferred in ["com.apple.keylayout.Russian", "com.apple.keylayout.RussianWin"] {
                if installed.contains(preferred) { return preferred }
            }
            return installed.first { $0.contains("Russian") && $0 != "com.apple.keylayout.Russian-Phonetic" }
        } else {
            for preferred in ["com.apple.keylayout.ABC", "com.apple.keylayout.US", "com.apple.keylayout.British"] {
                if installed.contains(preferred) { return preferred }
            }
            return installed.first { !$0.contains("Russian") }
        }
    }
    static func translate(_ key: UInt16, flags: CGEventFlags, source: TISInputSource) -> String {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return "" }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue()
        let layout = UnsafeRawPointer(CFDataGetBytePtr(data)).assumingMemoryBound(to: UCKeyboardLayout.self)
        var dead: UInt32 = 0, length = 0
        var chars = [UniChar](repeating: 0, count: 8)
        var mods: UInt32 = 0
        if flags.contains(.maskShift) { mods |= UInt32(shiftKey) }
        if flags.contains(.maskAlphaShift) { mods |= UInt32(alphaLock) }
        if flags.contains(.maskAlternate) { mods |= UInt32(optionKey) }
        let status = UCKeyTranslate(layout, key, UInt16(kUCKeyActionDown), mods >> 8, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &length, &chars)
        return status == noErr ? String(utf16CodeUnits: chars, count: length) : ""
    }
    struct Stroke { let key: UInt16; let flags: CGEventFlags; let text: String }
    private static var keyMaps: [String: [String: Stroke]] = [:]
    static func strokes(_ text: String, sourceID: String) -> [Stroke] {
        if keyMaps[sourceID] == nil, let source = source(forID: sourceID) {
            var map: [String: Stroke] = [:]
            // Prefer ordinary keys over Option dead-key combinations and keypad keys.
            for flags: CGEventFlags in [[], .maskShift, .maskAlternate, [.maskShift,.maskAlternate]] {
                for key: UInt16 in 0..<51 {
                    let value = translate(key, flags:flags, source:source)
                    if value.count == 1, map[value] == nil { map[value] = Stroke(key:key,flags:flags,text:value) }
                }
            }
            keyMaps[sourceID] = map
        }
        return text.map { character in
            let value = String(character)
            return keyMaps[sourceID]?[value] ?? Stroke(key:0,flags:[],text:value)
        }
    }
    static func text(_ key: UInt16, flags: CGEventFlags) -> String {
        guard let current = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { return "" }
        return translate(key, flags: flags, source: current)
    }
    static func text(_ key: UInt16, flags: CGEventFlags, sourceID: String) -> String {
        guard let source = source(forID: sourceID) else { return "" }
        return translate(key, flags: flags, source: source)
    }
    static func keyName(_ key: UInt16) -> String {
        guard let source = all.first(where: { property($0, kTISPropertyInputSourceID) == "com.apple.keylayout.ABC" })
            ?? TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else {
            return "Код \(key)"
        }
        let s = translate(key, flags: [], source: source)
        return s.isEmpty ? "Код \(key)" : s.uppercased()
    }
}
