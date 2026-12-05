import AppKit
import Quartz
import UniformTypeIdentifiers

final class LauncherPanel: NSPanel {
    weak var launcher: Launcher?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    // Quick Look (⌘Y) asks the responder chain who supplies the previews.
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = launcher
        panel.delegate = launcher
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }
}

/// Field that never shows a focus ring or bezel.
final class SearchField: NSTextField {
    override var allowsVibrancy: Bool { true }
}

class FlippedView: NSView { override var isFlipped: Bool { true } }

// MARK: - Row

final class RowView: FlippedView {
    let icon = NSImageView()
    let title = NSTextField(labelWithString: "")
    let subtitle = NSTextField(labelWithString: "")
    let shortcut = NSTextField(labelWithString: "")
    private let highlight = NSView()
    var selected = false { didSet { if oldValue != selected { restyle() } } }
    private var titleText = "", query = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        highlight.wantsLayer = true
        highlight.layer?.cornerRadius = 10
        highlight.layer?.cornerCurve = .continuous
        addSubview(highlight)
        icon.imageScaling = .scaleProportionallyUpOrDown
        addSubview(icon)
        for l in [title, subtitle, shortcut] {
            l.lineBreakMode = .byTruncatingMiddle
            l.cell?.truncatesLastVisibleLine = true
            l.allowsDefaultTighteningForTruncation = true
            addSubview(l)
        }
        title.font = .systemFont(ofSize: 14.5, weight: .regular)
        title.lineBreakMode = .byTruncatingTail
        subtitle.font = .systemFont(ofSize: 11.5)
        shortcut.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        shortcut.alignment = .right
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        highlight.frame = bounds.insetBy(dx: 8, dy: 1)
        icon.frame = NSRect(x: 22, y: (h - 30) / 2, width: 30, height: 30)
        shortcut.frame = NSRect(x: w - 64, y: (h - 15) / 2, width: 42, height: 15)
        title.frame = NSRect(x: 64, y: 6, width: w - 64 - 72, height: 19)
        subtitle.frame = NSRect(x: 64, y: 25, width: w - 64 - 72, height: 15)
    }

    func set(_ item: Item, query: String, index: Int, iconImage: NSImage?) {
        titleText = item.title
        self.query = query
        subtitle.stringValue = item.subtitle
        shortcut.stringValue = index < 9 ? "⌘\(index + 1)" : ""
        icon.image = iconImage
        restyle()
    }

    private func restyle() {
        let fg: NSColor = selected ? .white : .labelColor
        let a = NSMutableAttributedString(string: titleText, attributes: [
            .font: NSFont.systemFont(ofSize: 14.5, weight: .regular), .foregroundColor: fg])
        for r in Matcher.highlight(query, in: titleText) {
            a.addAttribute(.font, value: NSFont.systemFont(ofSize: 14.5, weight: .semibold), range: r)
        }
        title.attributedStringValue = a
        subtitle.textColor = selected ? NSColor.white.withAlphaComponent(0.8) : .secondaryLabelColor
        shortcut.textColor = selected ? NSColor.white.withAlphaComponent(0.75) : .tertiaryLabelColor
        highlight.layer?.backgroundColor = selected ? NSColor.controlAccentColor.cgColor : NSColor.clear.cgColor
    }
}

// MARK: - Controller

final class Launcher: NSObject, NSTextFieldDelegate, NSWindowDelegate, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    let engine: Engine
    let content = ContentSearch()
    private let panel: LauncherPanel
    private let root = FlippedView()
    private let field = SearchField()
    private let glyph = NSImageView()
    private let divider = NSBox()
    private var rows: [RowView] = []
    private var items: [Item] = []
    private var selected = 0
    private var generation = 0
    private var icons: NSCache<NSString, NSImage> = { let c = NSCache<NSString, NSImage>(); c.countLimit = 64; return c }()
    private var keyMonitor: Any?
    private var lastQuery = ""

    static let width: CGFloat = 680
    static let barHeight: CGFloat = 58
    static let rowHeight: CGFloat = 46
    static let maxRows = 9

    init(engine: Engine) {
        self.engine = engine
        panel = LauncherPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: Self.barHeight),
                              styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        super.init()
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.animationBehavior = .none
        panel.delegate = self
        panel.launcher = self
        build()
        engine.onIndexChange = { [weak self] _ in DispatchQueue.main.async { self?.refresh() } }
    }

    private func build() {
        let radius: CGFloat = 18
        let backdrop: NSView
        if #available(macOS 26.0, *), engine.config.style == "glass" {
            let g = NSGlassEffectView()
            g.cornerRadius = radius
            g.contentView = root
            backdrop = g
        } else {
            let v = NSVisualEffectView()
            v.material = .popover
            v.state = .active
            v.blendingMode = .behindWindow
            v.wantsLayer = true
            v.layer?.cornerRadius = radius
            v.layer?.cornerCurve = .continuous
            v.layer?.masksToBounds = true
            root.frame = v.bounds
            root.autoresizingMask = [.width, .height]
            v.addSubview(root)
            backdrop = v
        }
        backdrop.frame = NSRect(x: 0, y: 0, width: Self.width, height: Self.barHeight)
        backdrop.autoresizingMask = [.width, .height]
        // The glass sits inside a fully transparent container. As the window's own content view
        // it drew a square edge (and a square shadow) outside its rounded corners.
        let container = NSView(frame: backdrop.frame)
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        // Clip to the rounded shape: Liquid Glass otherwise paints a square rim at the window edge.
        container.layer?.cornerRadius = radius
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true
        container.autoresizingMask = [.width, .height]
        container.addSubview(backdrop)
        panel.contentView = container

        glyph.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 19, weight: .regular))
        glyph.contentTintColor = .secondaryLabelColor
        glyph.frame = NSRect(x: 22, y: (Self.barHeight - 24) / 2, width: 24, height: 24)
        root.addSubview(glyph)

        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 23, weight: .regular)
        field.textColor = .labelColor
        field.placeholderAttributedString = NSAttributedString(string: "Search", attributes: [
            .font: NSFont.systemFont(ofSize: 23, weight: .regular), .foregroundColor: NSColor.tertiaryLabelColor])
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self
        field.frame = NSRect(x: 58, y: (Self.barHeight - 30) / 2, width: Self.width - 58 - 20, height: 30)
        root.addSubview(field)

        divider.boxType = .separator
        divider.frame = NSRect(x: 0, y: Self.barHeight, width: Self.width, height: 1)
        divider.isHidden = true
        root.addSubview(divider)

        for i in 0..<Self.maxRows {
            let r = RowView(frame: NSRect(x: 0, y: Self.barHeight + 6 + CGFloat(i) * Self.rowHeight, width: Self.width, height: Self.rowHeight))
            r.isHidden = true
            let click = NSClickGestureRecognizer(target: self, action: #selector(rowClicked(_:)))
            r.addGestureRecognizer(click)
            root.addSubview(r)
            rows.append(r)
        }
    }

    // MARK: Show / hide

    var isVisible: Bool { panel.isVisible }

    func toggle() { isVisible ? hide() : show() }

    func show() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
        let vf = screen.visibleFrame
        topLeft = NSPoint(x: vf.midX - Self.width / 2, y: vf.minY + vf.height * 0.78)
        field.stringValue = ""
        setItems([])
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        installKeyMonitor()
        engine.launcherShown()
    }

    /// For screenshots and testing: show with a query typed in. Prints the window number.
    func demo(_ query: String) {
        show()
        field.stringValue = query
        refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [self] in
            let f = panel.frame, sh = (panel.screen ?? NSScreen.main!).frame
            // Screen rect in top-left coordinates, for `screencapture -R`.
            print("window \(panel.windowNumber) rect \(Int(f.minX)),\(Int(sh.maxY - f.maxY)),\(Int(f.width)),\(Int(f.height))"); fflush(stdout)
        }
    }

    func hide() {
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible { QLPreviewPanel.shared().orderOut(nil) }
        content.cancel()
        panel.orderOut(nil)
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        engine.launcherHidden()
    }

    var stayOpen = false
    func windowDidResignKey(_ notification: Notification) {
        if stayOpen { return }
        // Quick Look takes key focus but belongs to us; anything else means the user moved on.
        DispatchQueue.main.async { [self] in
            if let k = NSApp.keyWindow, k === panel || k is QLPreviewPanel { return }
            hide()
        }
    }

    private var topLeft = NSPoint.zero

    private func resize() {
        let n = min(items.count, Self.maxRows)
        let h = Self.barHeight + (n > 0 ? CGFloat(n) * Self.rowHeight + 12 : 0)
        panel.setFrame(NSRect(x: topLeft.x, y: topLeft.y - h, width: Self.width, height: h), display: true)
        panel.invalidateShadow() // shadow follows the rounded shape, not the square frame
        divider.isHidden = n == 0
    }

    // MARK: Query

    func controlTextDidChange(_ obj: Notification) { refresh() }

    private func refresh() {
        let text = field.stringValue
        generation += 1
        let gen = generation
        let prefix = engine.config.contentPrefix
        if !prefix.isEmpty, text.hasPrefix(prefix) {
            let pattern = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            guard pattern.count >= 2 else {
                setItems([Item(kind: .command, title: "Search file contents", subtitle: content.available ? "Type at least 2 characters" : "ripgrep (rg) not found — brew install ripgrep", path: "", score: 0)])
                return
            }
            // Short pause so a fast typist doesn't start one ripgrep per letter.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [self] in
                guard gen == generation else { return }
                setItems([Item(kind: .command, title: "Searching contents for “\(pattern)”…", subtitle: "", path: "", score: 0)])
                content.run(pattern, config: engine.config) { [weak self] found, done in
                    guard let self = self, gen == self.generation else { return }
                    if !found.isEmpty { self.setItems(found, query: pattern) }
                    else if done { self.setItems([Item(kind: .command, title: "No files contain “\(pattern)”", subtitle: "", path: "", score: 0)]) }
                }
            }
            return
        }
        content.cancel()
        engine.queue.async { [engine] in
            var r = engine.search(text)
            if r.isEmpty && !text.trimmingCharacters(in: .whitespaces).isEmpty && engine.isIndexing {
                r = [Item(kind: .command, title: "Indexing files…", subtitle: "Apps work already; files appear in a few seconds", path: "", score: 0)]
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, gen == self.generation else { return }
                self.setItems(r, query: text)
            }
        }
    }

    private func setItems(_ new: [Item], query: String = "") {
        items = new
        selected = 0
        lastQuery = query
        let words = query.split(separator: " ").last.map(String.init) ?? query
        for (i, r) in rows.enumerated() {
            if i < items.count {
                r.set(items[i], query: words, index: i, iconImage: icon(for: items[i]))
                r.selected = i == selected
                r.isHidden = false
            } else {
                r.isHidden = true
            }
        }
        resize()
    }

    private func select(_ i: Int) {
        guard !items.isEmpty else { return }
        selected = (i + items.count) % min(items.count, Self.maxRows)
        for (k, r) in rows.enumerated() { r.selected = k == selected }
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible { QLPreviewPanel.shared().reloadData() }
    }

    /// Index of the highlighted row (for tests).
    var selectedIndex: Int { selected }
    var resultTitles: [String] { items.map(\.title) }
    var queryText: String { field.stringValue }
    /// Sets the query as if typed (caret at the end), for the demo recorder.
    func setQuery(_ q: String) {
        field.stringValue = q
        field.currentEditor()?.selectedRange = NSRange(location: (q as NSString).length, length: 0)
        refresh()
    }
    func field_deselect() {
        if let ed = field.currentEditor() { ed.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0) }
    }

    private func icon(for item: Item) -> NSImage? {
        let key: String
        switch item.kind {
        case .app, .folder: key = item.path
        case .file, .content:
            let ext = (item.path as NSString).pathExtension.lowercased()
            key = "ext:" + ext
        case .setting: key = "settings"
        case .calc: key = "sym:equal"
        case .command: key = "sym:gear"
        }
        if let c = icons.object(forKey: key as NSString) { return c }
        let img: NSImage?
        switch item.kind {
        case .app, .folder: img = NSWorkspace.shared.icon(forFile: item.path)
        case .file, .content:
            let ext = (item.path as NSString).pathExtension
            img = NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        case .setting: img = NSWorkspace.shared.icon(forFile: "/System/Applications/System Settings.app")
        case .calc: img = NSImage(systemSymbolName: "equal.circle.fill", accessibilityDescription: nil)
        case .command: img = NSImage(systemSymbolName: "gearshape.fill", accessibilityDescription: nil)
        }
        if let i = img { icons.setObject(i, forKey: key as NSString) }
        return img
    }

    // MARK: Keys

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.moveDown(_:)): select(selected + 1); return true
        case #selector(NSResponder.moveUp(_:)): select(selected - 1); return true
        case #selector(NSResponder.insertNewline(_:)): activate(selected); return true
        case #selector(NSResponder.insertTab(_:)): complete(); return true
        case #selector(NSResponder.cancelOperation(_:)):
            if field.stringValue.isEmpty { hide() } else { field.stringValue = ""; refresh() }
            return true
        default: return false
        }
    }

    private func installKeyMonitor() {
        if keyMonitor != nil { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self = self, e.window === self.panel else { return e }
            return self.handleKey(e) ? nil : e
        }
    }

    /// Launcher shortcuts. Text editing (⌘A/⌘X/⌘V/⌘Z, ⌥⌫, ⌘⌫, ⌘←, ⌃A/⌃E…) is left to the
    /// text field and the Edit menu. Returns true when the key was handled here.
    func handleKey(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        let ch = e.charactersIgnoringModifiers?.lowercased() ?? ""
        let code = Int(e.keyCode)
        let isReturn = code == 36 || code == 76
        switch mods {
        case .control:
            if ch == "n" || ch == "j" { select(selected + 1); return true }
            if ch == "p" || ch == "k" { select(selected - 1); return true }
        case .command:
            if let d = Int(ch), d >= 1, d <= 9 { activate(d - 1); return true }
            if isReturn || ch == "r" { reveal(); return true }                        // ⌘↩ / ⌘R reveal in Finder
            if ch == "o" { activate(selected); return true }                          // ⌘O open
            if ch == "y" { toggleQuickLook(); return true }                           // ⌘Y Quick Look
            if code == 126 { select(0); return true }                                 // ⌘↑ first
            if code == 125 { select(min(items.count, Self.maxRows) - 1); return true } // ⌘↓ last
            if ch == "c", field.currentEditor()?.selectedRange.length ?? 0 == 0 {     // ⌘C with nothing selected
                if current(selected) != nil { copyPath(); return true }
            }
            if ch == "," { hide(); Windows.shared.showPreferences(); return true }
            if ch == "w" || ch == "q" || ch == "h" { hide(); return true }            // close, never quit by accident
        case [.command, .option]:
            if isReturn || ch == "c" { copyPath(); return true }                      // ⌥⌘C copy path, like Finder
        case .option:
            if isReturn { copyPath(); return true }                                   // ⌥↩ copy path
        case .shift:
            if isReturn { reveal(); return true }
        default: break
        }
        return false
    }

    private func toggleQuickLook() {
        guard let it = current(selected), [.file, .folder, .app, .content].contains(it.kind) else { return }
        if let rec = onAction { rec("quicklook", it); return }
        let ql = QLPreviewPanel.shared()!
        if ql.isVisible { ql.orderOut(nil) } else { ql.makeKeyAndOrderFront(nil) }
    }

    // QLPreviewPanelDataSource / Delegate
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { current(selected) == nil ? 0 : 1 }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        URL(fileURLWithPath: current(selected)?.path ?? "/") as NSURL
    }
    /// Arrow keys and ⌘Y keep working while the preview has focus.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        switch Int(event.keyCode) {
        case 125: select(selected + 1); return true
        case 126: select(selected - 1); return true
        case 36, 76: panel.orderOut(nil); activate(selected); return true
        case 53: panel.orderOut(nil); panel_refocus(); return true
        default:
            if handleKey(event) { return true }
            return false
        }
    }
    private func panel_refocus() { panel.makeKeyAndOrderFront(nil); panel.makeFirstResponder(field) }

    /// Tests set this to record actions instead of opening things.
    var onAction: ((String, Item) -> Void)?

    @objc private func rowClicked(_ g: NSClickGestureRecognizer) {
        if let r = g.view as? RowView, let i = rows.firstIndex(of: r) { activate(i) }
    }

    private func current(_ i: Int) -> Item? { i >= 0 && i < items.count ? items[i] : nil }

    private func activate(_ i: Int) {
        guard let it = current(i) else { return }
        if let rec = onAction { rec("open", it); return }
        let q = field.stringValue
        switch it.kind {
        case .calc:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(it.path, forType: .string)
        case .command:
            switch it.path {
            case "quit": NSApp.terminate(nil)
            case "rebuild": engine.queue.async { [engine] in engine.rebuild() }
            case "config": openConfig()
            case "prefs": hide(); Windows.shared.showPreferences()
            case "setup": hide(); Windows.shared.showWelcome()
            case "reload": engine.reloadConfig()
            default: return
            }
        case .app:
            let url = URL(fileURLWithPath: it.path)
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            learn(q, it.path)
        case .file, .folder, .content:
            NSWorkspace.shared.open(URL(fileURLWithPath: it.path))
            learn(q, it.path)
        case .setting:
            // path is "<x-apple.systempreferences URL>#<title>"; the title only keeps learned picks distinct.
            let url = String(it.path.split(separator: "#", maxSplits: 1)[0])
            if let u = URL(string: url) { NSWorkspace.shared.open(u) }
            learn(q, it.path)
        }
        hide()
    }

    private func learn(_ q: String, _ path: String) {
        let prefix = engine.config.contentPrefix
        guard !q.hasPrefix("/"), !q.hasPrefix("~"), prefix.isEmpty || !q.hasPrefix(prefix) else { return }
        engine.queue.async { [engine] in engine.learning.record(query: q, path: path) }
    }

    private func reveal() {
        guard let it = current(selected), [.file, .folder, .app, .content].contains(it.kind) else { return }
        if let rec = onAction { rec("reveal", it); return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: it.path)])
        hide()
    }

    private func copyPath() {
        guard let it = current(selected) else { return }
        if let rec = onAction { rec("copy", it); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(it.path, forType: .string)
        hide()
    }

    /// Tab: step into the selected folder (or take its full path) to browse from there.
    private func complete() {
        guard let it = current(selected), [.file, .folder, .app, .content].contains(it.kind) else { return }
        var p = abbreviateHome(it.path)
        if it.kind == .folder { p += "/" }
        field.stringValue = p
        field.currentEditor()?.selectedRange = NSRange(location: (p as NSString).length, length: 0)
        refresh()
    }

    private func openConfig() {
        _ = Config.load()
        NSWorkspace.shared.open(URL(fileURLWithPath: Config.path))
        hide()
    }
}
