import AppKit
import Carbon.HIToolbox

/// `Spot --keytest`: posts real key events through the app's event queue (the same path as a
/// keypress: local monitors, the Edit menu, the field editor) and checks what each shortcut did.
/// Launcher actions are recorded instead of performed; the clipboard is restored afterwards.
final class KeyTest {
    let launcher: Launcher
    var actions: [(String, String)] = []
    var failures = 0
    var steps: [() -> Void] = []
    let savedClipboard = NSPasteboard.general.string(forType: .string)

    init(launcher: Launcher) { self.launcher = launcher }

    static let codes: [Character: Int] = {
        var m: [Character: Int] = [" ": kVK_Space]
        let letters: [(Character, Int)] = [("a", kVK_ANSI_A), ("b", kVK_ANSI_B), ("c", kVK_ANSI_C), ("d", kVK_ANSI_D),
            ("e", kVK_ANSI_E), ("f", kVK_ANSI_F), ("g", kVK_ANSI_G), ("h", kVK_ANSI_H), ("i", kVK_ANSI_I), ("j", kVK_ANSI_J),
            ("k", kVK_ANSI_K), ("l", kVK_ANSI_L), ("m", kVK_ANSI_M), ("n", kVK_ANSI_N), ("o", kVK_ANSI_O), ("p", kVK_ANSI_P),
            ("q", kVK_ANSI_Q), ("r", kVK_ANSI_R), ("s", kVK_ANSI_S), ("t", kVK_ANSI_T), ("u", kVK_ANSI_U), ("v", kVK_ANSI_V),
            ("w", kVK_ANSI_W), ("x", kVK_ANSI_X), ("y", kVK_ANSI_Y), ("z", kVK_ANSI_Z), ("1", kVK_ANSI_1), ("2", kVK_ANSI_2)]
        for (c, k) in letters { m[c] = k }
        return m
    }()

    func post(_ chars: String, _ code: Int, _ mods: NSEvent.ModifierFlags = []) {
        guard let w = NSApp.windows.first(where: { $0 is LauncherPanel }) else { return }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: w.windowNumber, context: nil, characters: chars,
                                     charactersIgnoringModifiers: chars, isARepeat: false, keyCode: UInt16(code))!
            NSApp.postEvent(e, atStart: false)
        }
    }

    // Step builders. Each step runs after the previous one's events and searches have settled.
    func type(_ s: String) { steps.append { for c in s { self.post(String(c), Self.codes[c] ?? 0) } } }
    func cmd(_ c: Character, _ extra: NSEvent.ModifierFlags = []) { steps.append { self.post(String(c), Self.codes[c] ?? 0, NSEvent.ModifierFlags.command.union(extra)) } }
    func key(_ code: Int, _ mods: NSEvent.ModifierFlags = [], chars: String = "") { steps.append { self.post(chars, code, mods) } }
    func check(_ name: String, _ cond: @escaping () -> Bool) {
        steps.append {
            let ok = cond()
            if !ok { self.failures += 1 }
            print(ok ? "PASS" : "FAIL", name, ok ? "" : "  (query “\(self.launcher.queryText)”, row \(self.launcher.selectedIndex), last action \(self.actions.last.map { "\($0.0) \($0.1)" } ?? "none"))")
        }
    }
    func lastAction(_ kind: String, _ title: String? = nil) -> Bool {
        guard let a = actions.last else { return false }
        return a.0 == kind && (title == nil || a.1 == title)
    }
    func reset() { steps.append { self.actions.removeAll() } }

    func run() {
        launcher.stayOpen = true
        launcher.onAction = { [weak self] kind, item in self?.actions.append((kind, item.title)) }
        launcher.show()
        let clip = { NSPasteboard.general.string(forType: .string) ?? "" }
        let up = kVK_UpArrow, down = kVK_DownArrow, ret = kVK_Return, del = kVK_Delete

        type("calendar")
        check("typing fills the field") { self.launcher.queryText == "calendar" }
        check("Calendar is the top result") { self.launcher.resultTitles.first == "Calendar" }
        cmd("a"); type("x")
        check("⌘A selects all (typing replaces it)") { self.launcher.queryText == "x" }
        cmd("a"); cmd("x")
        check("⌘X cuts") { self.launcher.queryText == "" && clip() == "x" }
        cmd("v")
        check("⌘V pastes") { self.launcher.queryText == "x" }
        cmd("z")
        check("⌘Z undoes") { self.launcher.queryText == "" }
        cmd("z", .shift)
        check("⇧⌘Z redoes") { self.launcher.queryText == "x" }
        cmd("a"); type("hello world"); key(del, .option, chars: "\u{7f}")
        check("⌥⌫ deletes a word") { self.launcher.queryText == "hello " }
        key(del, .command, chars: "\u{7f}")
        check("⌘⌫ deletes to the start") { self.launcher.queryText == "" }
        type("term")
        check("results for “term”") { self.launcher.resultTitles.count >= 3 }
        key(down, chars: "\u{F701}")
        check("↓ moves down") { self.launcher.selectedIndex == 1 }
        key(up, chars: "\u{F700}")
        check("↑ moves up") { self.launcher.selectedIndex == 0 }
        key(down, .command, chars: "\u{F701}")
        check("⌘↓ jumps to the last row") { self.launcher.selectedIndex == min(self.launcher.resultTitles.count, 9) - 1 }
        key(up, .command, chars: "\u{F700}")
        check("⌘↑ jumps to the first row") { self.launcher.selectedIndex == 0 }
        key(kVK_ANSI_N, .control, chars: "n")
        check("⌃N moves down") { self.launcher.selectedIndex == 1 }
        key(kVK_ANSI_P, .control, chars: "p")
        check("⌃P moves up") { self.launcher.selectedIndex == 0 }
        reset(); key(ret, chars: "\r")
        check("↩ opens the selected result") { self.lastAction("open", "Terminal") }
        key(ret, .command, chars: "\r")
        check("⌘↩ reveals in Finder") { self.lastAction("reveal", "Terminal") }
        cmd("r")
        check("⌘R reveals in Finder") { self.lastAction("reveal", "Terminal") }
        cmd("o")
        check("⌘O opens") { self.lastAction("open", "Terminal") }
        key(ret, .option, chars: "\r")
        check("⌥↩ copies the path") { self.lastAction("copy", "Terminal") }
        cmd("c", .option)
        check("⌥⌘C copies the path") { self.lastAction("copy", "Terminal") }
        reset(); steps.append { self.launcher.field_deselect() }; cmd("c")
        check("⌘C with no text selected copies the path") { self.lastAction("copy", "Terminal") }
        reset(); cmd("a"); cmd("c")
        check("⌘C with text selected copies the text") { self.actions.isEmpty && clip() == "term" }
        cmd("2")
        check("⌘2 opens the second result") { self.lastAction("open") && self.actions.last?.1 == self.launcher.resultTitles[1] }
        cmd("y")
        check("⌘Y previews with Quick Look") { self.lastAction("quicklook", "Terminal") }
        cmd("a"); type("~/")
        check("~/ browses the home folder") { self.launcher.resultTitles.contains("Downloads") }
        type("downl"); key(kVK_Tab, chars: "\t")
        check("Tab steps into the selected folder") { self.launcher.queryText == "~/Downloads/" }
        key(kVK_Escape, chars: "\u{1b}")
        check("Esc clears the query") { self.launcher.queryText == "" }
        key(kVK_Escape, chars: "\u{1b}")
        check("Esc again closes the window") { !self.launcher.isVisible }
        steps.append { self.launcher.show() }
        cmd("w")
        check("⌘W closes the window") { !self.launcher.isVisible }
        steps.append { self.launcher.show() }
        cmd("q")
        check("⌘Q closes the window without quitting") { !self.launcher.isVisible }

        next(0)
    }

    private func next(_ i: Int) {
        guard i < steps.count else {
            if let s = savedClipboard { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }
            print(failures == 0 ? "all shortcuts pass" : "\(failures) failed")
            exit(failures == 0 ? 0 : 1)
        }
        steps[i]()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.next(i + 1) }
    }
}
