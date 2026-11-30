import Carbon.HIToolbox
import Foundation

/// Global hotkey via Carbon's RegisterEventHotKey (no Accessibility permission needed).
final class Hotkey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void
    private(set) var description = ""

    init(action: @escaping () -> Void) { self.action = action }

    static let keyCodes: [String: Int] = [
        "space": kVK_Space, "return": kVK_Return, "tab": kVK_Tab, "escape": kVK_Escape,
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
        "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
        "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
        "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
        "y": kVK_ANSI_Y, "z": kVK_ANSI_Z, "/": kVK_ANSI_Slash, ";": kVK_ANSI_Semicolon, "`": kVK_ANSI_Grave,
    ]

    /// Whether macOS's own Spotlight shortcut (⌘Space) is still on.
    static var spotlightOwnsCmdSpace: Bool {
        guard let d = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys"),
              let s = d["64"] as? [String: Any] else { return true }
        if let b = s["enabled"] as? Bool { return b }
        return ((s["enabled"] as? Int) ?? 1) != 0
    }

    func register(_ spec: String) -> Bool {
        unregister()
        var s = spec.lowercased()
        if s == "auto" { s = Self.spotlightOwnsCmdSpace ? "alt+space" : "cmd+space" }
        var mods: UInt32 = 0
        var key: Int?
        for part in s.split(separator: "+").map({ String($0).trimmingCharacters(in: .whitespaces) }) {
            switch part {
            case "cmd", "command", "⌘": mods |= UInt32(cmdKey)
            case "alt", "opt", "option", "⌥": mods |= UInt32(optionKey)
            case "ctrl", "control", "⌃": mods |= UInt32(controlKey)
            case "shift", "⇧": mods |= UInt32(shiftKey)
            default: key = Self.keyCodes[part]
            }
        }
        guard let k = key else { NSLog("spot: unknown hotkey \(spec)"); return false }
        var spec2 = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, info in
            Unmanaged<Hotkey>.fromOpaque(info!).takeUnretainedValue().action()
            return noErr
        }, 1, &spec2, me, &handler)
        let id = EventHotKeyID(signature: OSType(0x5350_4F54), id: 1)
        let st = RegisterEventHotKey(UInt32(k), mods, id, GetApplicationEventTarget(), 0, &ref)
        description = s
        return st == noErr
    }

    func unregister() {
        if let r = ref { UnregisterEventHotKey(r); ref = nil }
        if let h = handler { RemoveEventHandler(h); handler = nil }
    }
}
