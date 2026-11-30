import AppKit
import ServiceManagement
import SwiftUI

// MARK: - Model

/// State shared by the welcome and preferences windows.
final class SpotModel: ObservableObject {
    enum Access { case unknown, granted, denied }
    struct Folder: Identifiable {
        let name: String
        let path: String
        var access: Access
        var id: String { path }
    }

    let engine: Engine
    @Published var folders: [Folder] = []
    @Published var askingForAccess = false
    @Published var spotlightOwnsCmdSpace = Hotkey.spotlightOwnsCmdSpace
    @Published var activeHotkey = ""
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published var indexStatus = ""
    @Published var config: Config { didSet { configChanged(from: oldValue) } }
    private var timer: Timer?
    var applyHotkey: (String) -> String = { $0 }

    private static let askedKey = "askedForFolderAccess"

    init(engine: Engine) {
        self.engine = engine
        config = engine.config
        let home = NSHomeDirectory()
        var list: [Folder] = [
            Folder(name: "Desktop", path: home + "/Desktop", access: .unknown),
            Folder(name: "Documents", path: home + "/Documents", access: .unknown),
            Folder(name: "Downloads", path: home + "/Downloads", access: .unknown),
        ]
        let icloud = home + "/Library/Mobile Documents/com~apple~CloudDocs"
        if FileManager.default.fileExists(atPath: icloud) { list.append(Folder(name: "iCloud Drive", path: icloud, access: .unknown)) }
        folders = list
        // Once macOS has asked, checking again is silent, so the status can be shown right away.
        if UserDefaults.standard.bool(forKey: Self.askedKey) { checkFolders() }
    }

    var allFoldersGranted: Bool { folders.allSatisfy { $0.access == .granted } }
    var anyFolderDenied: Bool { folders.contains { $0.access == .denied } }
    var cmdSpaceReady: Bool { !spotlightOwnsCmdSpace && activeHotkey == "cmd+space" }

    func startPolling() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }
    func stopPolling() { timer?.invalidate(); timer = nil }

    func refresh() {
        spotlightOwnsCmdSpace = Hotkey.spotlightOwnsCmdSpace
        launchAtLogin = SMAppService.mainApp.status == .enabled
        let engine = self.engine
        engine.queue.async {
            let s = engine.isIndexing ? "Indexing your files…" : engine.statusLine
            DispatchQueue.main.async { self.indexStatus = s }
        }
    }

    /// Reads each folder once. The first read is what makes macOS show its permission prompt.
    func requestFolderAccess() {
        askingForAccess = true
        UserDefaults.standard.set(true, forKey: Self.askedKey)
        let paths = folders.map(\.path)
        DispatchQueue.global(qos: .userInitiated).async {
            var results: [String: Access] = [:]
            for p in paths {
                let ok = (try? FileManager.default.contentsOfDirectory(atPath: p)) != nil
                results[p] = ok ? .granted : .denied
                DispatchQueue.main.async { self.setAccess(p, results[p]!) }
            }
            DispatchQueue.main.async {
                self.askingForAccess = false
                // Folders that just opened up need indexing.
                self.engine.queue.async { self.engine.rebuild() }
            }
        }
    }

    func checkFolders() {
        let paths = folders.map(\.path)
        DispatchQueue.global(qos: .utility).async {
            for p in paths {
                let ok = (try? FileManager.default.contentsOfDirectory(atPath: p)) != nil
                DispatchQueue.main.async { self.setAccess(p, ok ? .granted : .denied) }
            }
        }
    }

    private func setAccess(_ path: String, _ a: Access) {
        if let i = folders.firstIndex(where: { $0.path == path }) { folders[i].access = a }
    }

    func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!)
    }

    /// Turns off Spotlight's ⌘Space (the same switch as System Settings › Keyboard › Keyboard
    /// Shortcuts › Spotlight) and gives the shortcut to Spot.
    func takeOverCmdSpace() {
        setSpotlightShortcut(enabled: false)
        var c = config
        c.hotkey = "cmd+space"
        config = c
    }

    /// Gives ⌘Space back to Spotlight; Spot moves to ⌥Space.
    func giveCmdSpaceBack() {
        var c = config
        c.hotkey = "alt+space"
        config = c
        setSpotlightShortcut(enabled: true)
    }

    private func setSpotlightShortcut(enabled: Bool) {
        let value = "<dict><key>enabled</key><\(enabled ? "true" : "false")/><key>value</key><dict><key>parameters</key><array><integer>32</integer><integer>49</integer><integer>1048576</integer></array><key>type</key><string>standard</string></dict></dict>"
        run("/usr/bin/defaults", ["write", "com.apple.symbolichotkeys", "AppleSymbolicHotKeys", "-dict-add", "64", value])
        run("/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings", ["-u"])
        spotlightOwnsCmdSpace = enabled
        activeHotkey = applyHotkey(config.hotkey)
    }

    private func run(_ exe: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        try? p.run(); p.waitUntilExit()
    }

    func setLaunchAtLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { NSLog("spot: login item: \(error)") }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func configChanged(from old: Config) {
        config.save()
        engine.reloadConfig()
        if config.hotkey != old.hotkey { activeHotkey = applyHotkey(config.hotkey) }
    }

    func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Index"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        var c = config
        for url in panel.urls {
            let p = abbreviateHome(url.path)
            if !c.roots.contains(p) { c.roots.append(p) }
        }
        config = c
    }

    func removeFolder(_ root: String) {
        var c = config
        c.roots.removeAll { $0 == root }
        config = c
    }

    func rebuildIndex() { engine.queue.async { [engine] in engine.rebuild() } }

    func forgetLearned() { engine.queue.async { [engine] in engine.learning.reset() } }

    func relaunch() {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}

// MARK: - Windows

final class Windows: NSObject, NSWindowDelegate {
    static let shared = Windows()
    var model: SpotModel!
    var onWelcomeDone: (() -> Void)?
    private var welcome: NSWindow?
    private var prefs: NSWindow?

    func showWelcome() {
        if welcome == nil {
            welcome = makeWindow(WelcomeView(model: model, done: { [weak self] in
                self?.welcome?.close()
                self?.onWelcomeDone?()
            }), title: "Welcome to Spot")
        }
        present(welcome!)
    }

    func showPreferences() {
        if prefs == nil { prefs = makeWindow(PreferencesView(model: model), title: "Spot Preferences") }
        present(prefs!)
    }

    private func makeWindow<V: View>(_ view: V, title: String) -> NSWindow {
        let w = NSWindow(contentViewController: NSHostingController(rootView: view))
        w.title = title
        w.styleMask = [.titled, .closable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.delegate = self
        return w
    }

    private func present(_ w: NSWindow) {
        model.startPolling()
        w.center()
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async { [self] in
            if !(welcome?.isVisible ?? false) && !(prefs?.isVisible ?? false) { model.stopPolling() }
        }
    }
}

// MARK: - Welcome

struct AppGlyph: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.36, green: 0.55, blue: 1.0), Color(red: 0.47, green: 0.33, blue: 0.95)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            Image(systemName: "magnifyingglass").font(.system(size: 34, weight: .semibold)).foregroundStyle(.white)
        }
        .frame(width: 76, height: 76)
        .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
    }
}

struct StatusMark: View {
    let done: Bool
    var body: some View {
        Image(systemName: done ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 20))
            .foregroundStyle(done ? Color.green : Color.secondary.opacity(0.5))
    }
}

struct WelcomeView: View {
    @ObservedObject var model: SpotModel
    let done: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            AppGlyph().padding(.top, 8)
            Text("Welcome to Spot").font(.system(size: 26, weight: .bold)).padding(.top, 16)
            Text("Apps first, then settings, then your files.")
                .foregroundStyle(.secondary).padding(.top, 4)

            VStack(spacing: 0) {
                step(done: model.allFoldersGranted, symbol: "folder",
                     title: "Let Spot see your files",
                     detail: "macOS asks once for each folder. Spot reads file names to build its index; nothing leaves your Mac.") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) { ForEach(model.folders) { FolderChip(folder: $0) } }
                        HStack {
                            if model.anyFolderDenied {
                                Button("Open Privacy Settings") { model.openPrivacySettings() }
                            } else if !model.allFoldersGranted {
                                Button(model.askingForAccess ? "Waiting for macOS…" : "Allow Access") { model.requestFolderAccess() }
                                    .disabled(model.askingForAccess)
                            }
                        }
                    }
                }
                Divider().padding(.leading, 56)
                step(done: model.cmdSpaceReady, symbol: "command",
                     title: "Open Spot with ⌘Space",
                     detail: model.cmdSpaceReady ? "⌘Space opens Spot. Spotlight's own shortcut is off; you can give it back in Preferences."
                        : "This turns off Spotlight's ⌘Space shortcut so Spot can use it. Until then, Spot opens with \(Self.pretty(model.activeHotkey)).") {
                    if !model.cmdSpaceReady { Button("Use ⌘Space") { model.takeOverCmdSpace() } }
                }
                Divider().padding(.leading, 56)
                step(done: model.launchAtLogin, symbol: "power", title: "Start at login",
                     detail: "Spot keeps its index in memory, so it is instant when you need it.") {
                    Toggle("", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                        .toggleStyle(.switch).labelsHidden()
                }
            }
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
            .padding(.top, 24)

            HStack {
                Text(model.indexStatus).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Start Using Spot", action: done)
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
            }
            .padding(.top, 20)
        }
        .padding(.horizontal, 32).padding(.bottom, 28).padding(.top, 36)
        .frame(width: 560)
    }

    static func pretty(_ spec: String) -> String {
        spec.split(separator: "+").map { p -> String in
            switch p { case "cmd": return "⌘"; case "alt": return "⌥"; case "ctrl": return "⌃"; case "shift": return "⇧"
            case "space": return "Space"; default: return p.uppercased() }
        }.joined()
    }

    @ViewBuilder
    private func step<A: View>(done: Bool, symbol: String, title: String, detail: String, @ViewBuilder action: () -> A) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                action().padding(.top, 4)
            }
            Spacer(minLength: 8)
            StatusMark(done: done)
        }
        .padding(16)
    }
}

struct FolderChip: View {
    let folder: SpotModel.Folder
    var body: some View {
        HStack(spacing: 4) {
            switch folder.access {
            case .granted: Image(systemName: "checkmark").foregroundStyle(.green)
            case .denied: Image(systemName: "xmark").foregroundStyle(.red)
            case .unknown: EmptyView()
            }
            Text(folder.name)
        }
        .font(.caption)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
    }
}

// MARK: - Preferences

struct PreferencesView: View {
    @ObservedObject var model: SpotModel
    @State private var confirmForget = false

    static let hotkeys = [("⌘ Space", "cmd+space"), ("⌥ Space", "alt+space"), ("⌃ Space", "ctrl+space"), ("⇧⌘ Space", "cmd+shift+space")]

    var body: some View {
        Form {
            Section("Shortcut") {
                Picker("Open Spot with", selection: hotkeyBinding) {
                    ForEach(Self.hotkeys, id: \.1) { Text($0.0).tag($0.1) }
                }
                if hotkeyBinding.wrappedValue == "cmd+space" && model.spotlightOwnsCmdSpace {
                    LabeledContent("Spotlight still uses ⌘Space") {
                        Button("Turn Off Spotlight's ⌘Space") { model.takeOverCmdSpace() }
                    }
                } else if hotkeyBinding.wrappedValue != "cmd+space" && !model.spotlightOwnsCmdSpace {
                    LabeledContent("⌘Space is unused") {
                        Button("Give ⌘Space Back to Spotlight") { model.giveCmdSpaceBack() }
                    }
                }
                Toggle("Start Spot at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
            }

            Section {
                Picker("Window style", selection: Binding(get: { model.config.style }, set: { model.config.style = $0 })) {
                    Text("Liquid Glass").tag("glass")
                    Text("Solid").tag("solid")
                }
                if model.config.style != model.engine.startupStyle {
                    LabeledContent("Takes effect after a restart") { Button("Restart Spot") { model.relaunch() } }
                }
            } header: { Text("Appearance") }

            Section {
                ForEach(model.config.roots, id: \.self) { root in
                    HStack {
                        Image(systemName: "folder").foregroundStyle(.secondary)
                        Text(root == "~/Library/Mobile Documents/com~apple~CloudDocs" ? "iCloud Drive" : root)
                        Spacer()
                        Button { model.removeFolder(root) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .disabled(model.config.roots.count == 1)
                    }
                }
                Button("Add Folder…") { model.addFolder() }
                Toggle("Include hidden files and folders", isOn: Binding(get: { model.config.includeHidden }, set: { model.config.includeHidden = $0 }))
                TextField("Search file contents with prefix", text: Binding(get: { model.config.contentPrefix }, set: { model.config.contentPrefix = $0 }))
            } header: { Text("Folders to Index") } footer: {
                Text("Build output, dependencies (node_modules, .git, vendor…) and ~/Library are skipped. The full list is in the config file.")
                    .foregroundStyle(.secondary)
            }

            Section("Folder Access") {
                HStack(spacing: 6) { ForEach(model.folders) { FolderChip(folder: $0) } }
                HStack {
                    if model.folders.contains(where: { $0.access == .unknown }) {
                        Button("Allow Access") { model.requestFolderAccess() }.disabled(model.askingForAccess)
                    }
                    Button("Open Privacy Settings") { model.openPrivacySettings() }
                }
            }

            Section("Index") {
                LabeledContent("Status", value: model.indexStatus)
                HStack {
                    Button("Rebuild Index") { model.rebuildIndex() }
                    Button("Forget What Spot Learned…") { confirmForget = true }
                }
            }

            Section("Advanced") {
                HStack {
                    Button("Open Config File") { NSWorkspace.shared.open(URL(fileURLWithPath: Config.path)) }
                    Button("Show Welcome Screen") { Windows.shared.showWelcome() }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 640)
        .confirmationDialog("Forget what Spot learned?", isPresented: $confirmForget) {
            Button("Forget", role: .destructive) { model.forgetLearned() }
        } message: {
            Text("Spot ranks the things you open for a query first the next time. This clears that history.")
        }
    }

    private var hotkeyBinding: Binding<String> {
        Binding(get: {
            let h = model.config.hotkey
            return h == "auto" ? (model.spotlightOwnsCmdSpace ? "alt+space" : "cmd+space") : h
        }, set: { model.config.hotkey = $0 })
    }
}
