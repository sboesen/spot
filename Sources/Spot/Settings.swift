import Foundation

/// One searchable System Settings destination: a pane ("Displays") or a section inside one ("True Tone").
struct SettingEntry {
    let title: String
    let pane: String          // pane name, same as title for the pane itself
    let url: String           // x-apple.systempreferences:<extension id>
    let isPane: Bool
    let keys: [[UInt8]]       // folded title, plus the title without punctuation ("wifi" for "Wi‑Fi")
    let keywords: [[UInt8]]   // folded search terms from the pane's own index
}

/// Reads the panes System Settings itself shows, from their ExtensionKit bundles.
enum SettingsCatalog {
    static let folder = "/System/Library/ExtensionKit/Extensions"

    /// Plist names that are internal identifiers rather than what Settings shows.
    static let renames: [String: String] = [
        "PowerPreferences": "Battery", "LockScreen": "Lock Screen", "LoginItems": "Login Items",
        "MouseExtension": "Mouse", "TrackpadExtension": "Trackpad", "TimeMachineSettings": "Time Machine",
        "SoftwareUpdateSettingsExtension": "Software Update", "WiFiSettings": "Wi-Fi",
        "FocusSettingsExtension": "Focus", "ControlCenterSettings": "Control Center",
        "AccessibilitySettingsExtension": "Accessibility", "HeadphoneSettingsExtension": "Headphones",
        "InternetAccountsSettingsExtension": "Internet Accounts", "UsersGroups": "Users & Groups",
        "DateAndTime Extension": "Date & Time", "AirDropHandoffExtension": "AirDrop & Handoff",
        "CDs & DVDs Settings Extension": "CDs & DVDs", "CoverageSettingPane_macOS": "AppleCare & Warranty",
        "Privacy": "Privacy & Security", "Desktop": "Desktop & Dock", "Home": "Home",
        "FollowUp": "", "Class Progress": "", "Classroom": "",
    ]

    static func scan() -> [SettingEntry] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder) else { return [] }
        var out: [SettingEntry] = []
        var seenTitles = Set<String>()
        for n in names where n.hasSuffix(".appex") {
            let path = folder + "/" + n
            guard let b = Bundle(path: path), let info = b.infoDictionary,
                  let ex = info["EXAppExtensionAttributes"] as? [String: Any],
                  ex["EXExtensionPointIdentifier"] as? String == "com.apple.Settings.extension.ui",
                  let id = info["CFBundleIdentifier"] as? String else { continue }
            let raw = (b.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
                ?? (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? ""
            let name = renames[raw] ?? raw
            if name.isEmpty { continue }
            let url = "x-apple.systempreferences:" + id
            let attrs = ex["SettingsExtensionAttributes"] as? [String: Any]
            let sections = searchTerms(b, attrs?["searchTermsFileName"] as? String)
            // Words the pane is indexed under, minus the ones that just repeat its sections.
            var paneWords = sections.flatMap { $0.1 }
            paneWords = Array(Set(paneWords)).sorted()
            if seenTitles.insert(name.lowercased()).inserted {
                out.append(SettingEntry(title: name, pane: name, url: url, isPane: true,
                                        keys: matchKeys(name), keywords: paneWords.map { Token($0).bytes }))
            }
            for (title, words) in sections where !title.isEmpty && title.lowercased() != name.lowercased() {
                guard seenTitles.insert((name + "/" + title).lowercased()).inserted else { continue }
                out.append(SettingEntry(title: title, pane: name, url: url, isPane: false,
                                        keys: matchKeys(title), keywords: words.map { Token($0).bytes }))
            }
        }
        return out
    }

    static func matchKeys(_ s: String) -> [[UInt8]] {
        let plain = String(s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == " " }.map(Character.init))
        return plain == s ? [Token(s).bytes] : [Token(s).bytes, Token(plain).bytes]
    }

    /// Parses a pane's English `*.searchTerms` file: section title → index words.
    private static func searchTerms(_ b: Bundle, _ hint: String?) -> [(String, [String])] {
        var files: [String] = []
        if let h = hint, let p = b.path(forResource: h, ofType: "searchTerms", inDirectory: nil, forLocalization: "en") { files.append(p) }
        if files.isEmpty {
            files = (b.paths(forResourcesOfType: "searchTerms", inDirectory: nil, forLocalization: "en"))
        }
        var out: [(String, [String])] = []
        for f in files {
            guard let d = NSDictionary(contentsOfFile: f) as? [String: Any] else { continue }
            for (_, v) in d {
                guard let sec = v as? [String: Any], let list = sec["localizableStrings"] as? [[String: Any]] else { continue }
                for e in list {
                    let title = (e["title"] as? String ?? "").trimmingCharacters(in: .whitespaces)
                    let words = (e["index"] as? String ?? "").split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    out.append((title, words))
                }
            }
        }
        return out
    }
}
