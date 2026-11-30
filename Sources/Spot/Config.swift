import Foundation

/// User configuration, read from ~/.config/spot/config.json (written with defaults on first run).
struct Config: Codable {
    /// "auto" uses cmd+space when Spotlight's shortcut is disabled, otherwise alt+space.
    var hotkey: String = "auto"
    /// Folders to index. "~" is expanded.
    var roots: [String] = ["~", "~/Library/Mobile Documents/com~apple~CloudDocs"]
    /// Full paths never descended into.
    var excludePaths: [String] = [
        "~/Library", "~/.Trash",
        // iCloud Drive mirrors these; they are already indexed via ~/Desktop and ~/Documents.
        "~/Library/Mobile Documents/com~apple~CloudDocs/Desktop",
        "~/Library/Mobile Documents/com~apple~CloudDocs/Documents",
    ]
    /// Directory names never descended into, anywhere.
    var excludeNames: [String] = [
        "node_modules", "bower_components", ".git", ".hg", ".svn", "target", "build", "dist", "out",
        ".build", "DerivedData", "Pods", "Carthage", ".venv", "venv", "env", "__pycache__",
        "site-packages", "dist-packages", ".next", ".nuxt", ".cache", ".gradle", ".tox",
        ".mypy_cache", ".pytest_cache", ".ruff_cache", ".terraform", "vendor", "CMakeFiles",
        "_build", "deps", ".stack-work", "elm-stuff", ".dart_tool", "zig-cache", ".zig-cache",
        "zig-out", "Intermediate", "Binaries", "Saved", "obj", ".swiftpm", "_deps",
        "build-*", "cmake-build-*", "*.egg-info", "bazel-*",
    ]
    /// File extensions never indexed.
    var excludeExtensions: [String] = ["pyc", "pyo", "o", "a", "class", "dylib", "so", "d", "lock", "tmp", "swp"]
    /// Folder extensions shown as one item and not descended into.
    var packageExtensions: [String] = [
        "app", "bundle", "framework", "photoslibrary", "xcarchive", "plugin", "kext", "appex",
        "musiclibrary", "logicx", "band", "sparsebundle", "xcassets", "lproj", "xcodeproj",
        "xcworkspace", "playground", "rtfd", "pages", "numbers", "key", "mlmodelc", "dsym",
        "docarchive", "imovielibrary", "fcpbundle", "tvlibrary", "lrdata", "sketch", "scnassets", "xcresult", "nib", "storyboardc", "car",
    ]
    var includeHidden: Bool = false
    /// Start a query with this to search file contents with ripgrep.
    var contentPrefix: String = "'"
    /// Extra names for apps, e.g. {"term": "Terminal"}.
    var aliases: [String: String] = [:]
    /// "glass" (macOS 26 Liquid Glass) or "solid".
    var style: String = "glass"

    init() {}

    /// Missing keys keep their defaults, so a config written by an older Spot still loads.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config()
        hotkey = try c.decodeIfPresent(String.self, forKey: .hotkey) ?? d.hotkey
        roots = try c.decodeIfPresent([String].self, forKey: .roots) ?? d.roots
        excludePaths = try c.decodeIfPresent([String].self, forKey: .excludePaths) ?? d.excludePaths
        excludeNames = try c.decodeIfPresent([String].self, forKey: .excludeNames) ?? d.excludeNames
        excludeExtensions = try c.decodeIfPresent([String].self, forKey: .excludeExtensions) ?? d.excludeExtensions
        packageExtensions = try c.decodeIfPresent([String].self, forKey: .packageExtensions) ?? d.packageExtensions
        includeHidden = try c.decodeIfPresent(Bool.self, forKey: .includeHidden) ?? d.includeHidden
        contentPrefix = try c.decodeIfPresent(String.self, forKey: .contentPrefix) ?? d.contentPrefix
        aliases = try c.decodeIfPresent([String: String].self, forKey: .aliases) ?? d.aliases
        style = try c.decodeIfPresent(String.self, forKey: .style) ?? d.style
    }

    func save() {
        guard Config.demoDir == nil else { return }
        try? FileManager.default.createDirectory(atPath: Config.dir, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self) { try? data.write(to: URL(fileURLWithPath: Config.path), options: .atomic) }
    }

    static let dir = (NSHomeDirectory() as NSString).appendingPathComponent(".config/spot")
    static let path = (dir as NSString).appendingPathComponent("config.json")

    /// `SPOT_DEMO_DIR=/some/folder`: index only that folder, keep the index and learned picks there,
    /// and show it as "~". Used to record the README demo without anyone's real files.
    static let demoDir: String? = ProcessInfo.processInfo.environment["SPOT_DEMO_DIR"].map { ($0 as NSString).standardizingPath }

    static func load() -> Config {
        if let d = demoDir {
            var c = Config()
            c.roots = [d]
            c.excludePaths = []
            if let st = ProcessInfo.processInfo.environment["SPOT_STYLE"] { c.style = st }
            return c
        }
        if let data = FileManager.default.contents(atPath: path) {
            do { return try JSONDecoder().decode(Config.self, from: data) }
            catch { NSLog("spot: bad config, using defaults: \(error)") }
        } else {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(Config()) { FileManager.default.createFile(atPath: path, contents: data) }
        }
        return Config()
    }

    /// Changes to these invalidate a saved index.
    var indexFingerprint: String {
        let parts: [[String]] = [roots, excludePaths, excludeNames, excludeExtensions, packageExtensions, [includeHidden ? "h" : "-"]]
        return parts.map { $0.joined(separator: ",") }.joined(separator: "|")
    }
}

func expandTilde(_ p: String) -> String { (p as NSString).expandingTildeInPath }

func abbreviateHome(_ p: String) -> String {
    let home = Config.demoDir ?? NSHomeDirectory()
    if p == home { return "~" }
    if p.hasPrefix(home + "/") { return "~" + p.dropFirst(home.count) }
    return p
}
