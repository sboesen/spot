import AppKit
import ServiceManagement

let args = CommandLine.arguments
if args.contains(where: { ["--query", "--bench", "--rebuild", "--watch-test"].contains($0) }) { CLI.run(args) }

final class AppDelegate: NSObject, NSApplicationDelegate {
    var engine: Engine!
    var launcher: Launcher!
    var hotkey: Hotkey!
    var saveTimer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        let config = Config.load()
        engine = Engine(config: config)
        engine.start()
        launcher = Launcher(engine: engine)
        hotkey = Hotkey { [weak self] in self?.launcher.toggle() }
        if !hotkey.register(config.hotkey) {
            NSLog("spot: could not register \(config.hotkey); falling back to alt+space")
            _ = hotkey.register("alt+space")
        }
        NSLog("spot: ready, hotkey \(hotkey.description)")
        saveTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            self?.engine.queue.async { self?.engine.saveNow() }
        }
        // Start at login when installed as an app bundle in an Applications folder.
        if Bundle.main.bundlePath.contains("/Applications/"), SMAppService.mainApp.status != .enabled {
            try? SMAppService.mainApp.register()
        }
        if args.contains("--show") { launcher.show() }
        if let i = args.firstIndex(of: "--demo"), i + 1 < args.count {
            launcher.stayOpen = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.launcher.demo(args[i + 1]) }
        }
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
