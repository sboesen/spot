import AppKit
import ServiceManagement

let args = CommandLine.arguments
if args.contains(where: { ["--query", "--bench", "--rebuild", "--watch-test", "--bench-median", "--verify-cache"].contains($0) }) { CLI.run(args) }

final class AppDelegate: NSObject, NSApplicationDelegate {
    var engine: Engine!
    var launcher: Launcher!
    var hotkey: Hotkey!
    var saveTimer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        installEditMenu()
        let config = Config.load()
        engine = Engine(config: config)
        engine.start()
        // Older versions kept the whole index in one 90 MB file that was read into memory; it is no longer used.
        if Config.demoDir == nil { try? FileManager.default.removeItem(atPath: Engine.legacySnapshotPath) }
        launcher = Launcher(engine: engine)
        hotkey = Hotkey { [weak self] in self?.launcher.toggle() }
        if Config.demoDir != nil || args.contains("--keytest") {
            // Test and demo runs leave the real Spot's hotkey alone.
        } else if !hotkey.register(config.hotkey) {
            NSLog("spot: could not register \(config.hotkey); falling back to alt+space")
            _ = hotkey.register("alt+space")
        }
        NSLog("spot: ready, hotkey \(hotkey.description)")

        let model = SpotModel(engine: engine)
        model.activeHotkey = hotkey.description
        model.applyHotkey = { [weak self] spec in
            guard let self = self else { return spec }
            if !self.hotkey.register(spec) { _ = self.hotkey.register("alt+space") }
            return self.hotkey.description
        }
        Windows.shared.model = model
        Windows.shared.onWelcomeDone = { [weak self] in self?.launcher.show() }
        let testRun = Config.demoDir != nil || args.contains(where: { ["--keytest", "--record-demo", "--demo", "--show"].contains($0) })
        if args.contains("--welcome") || (!testRun && !UserDefaults.standard.bool(forKey: "didShowWelcome")) {
            UserDefaults.standard.set(true, forKey: "didShowWelcome")
            Windows.shared.showWelcome()
        }
        if args.contains("--prefs") { Windows.shared.showPreferences() }
        saveTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            self?.engine.queue.async { self?.engine.saveNow() }
        }
        if args.contains("--show") { launcher.show() }
        if let i = args.firstIndex(of: "--record-demo"), i + 1 < args.count {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { DemoRecorder(launcher: self.launcher, out: args[i + 1]).run() }
        }
        if args.contains("--keytest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { KeyTest(launcher: self.launcher).run() }
        }
        if let i = args.firstIndex(of: "--demo"), i + 1 < args.count {
            launcher.stayOpen = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.launcher.demo(args[i + 1]) }
        }
    }

    /// Spot never shows a menu bar, but ⌘A/⌘C/⌘V/⌘X/⌘Z in the search field are routed
    /// through the main menu's key equivalents, so it needs an (invisible) Edit menu.
    private func installEditMenu() {
        let main = NSMenu()
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        NSApp.mainMenu = main
    }

    /// Opening the app again (Finder, `open -a Spot`) shows the launcher.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        launcher.show()
        return false
    }

    func applicationWillTerminate(_ n: Notification) {
        engine.queue.sync { engine.saveNow() }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
