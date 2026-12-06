import Foundation
import AppKit
import CoreServices

struct Item {
    enum Kind { case app, setting, folder, file, calc, command, content }
    var kind: Kind
    var title: String
    var subtitle: String
    var path: String      // file path, calc value, or command id
    var score: Int32
}

struct Hit { var id: Int32; var score: Int32 }

/// The entries that matched a query, one bit per entry (190 KB for 1.5M entries, however many matched).
/// The next keystroke only needs to look at these. Entries are addressed by rank (the n-th match), so
/// the work splits into the same slices as a plain list of ids would.
struct MatchSet {
    let words: [UInt64]
    private let before: [UInt32]   // set bits in all words ahead of word w
    let count: Int

    init(words: [UInt64]) {
        self.words = words
        var b = [UInt32](repeating: 0, count: words.count + 1)
        var n: UInt32 = 0
        for (w, x) in words.enumerated() { b[w] = n; n &+= UInt32(x.nonzeroBitCount) }
        b[words.count] = n
        before = b
        count = Int(n)
    }

    /// Walks the matches from rank `lo` upward without materializing them.
    struct Cursor {
        private let words: UnsafePointer<UInt64>
        private var w: Int
        private var x: UInt64
        fileprivate init(words: UnsafePointer<UInt64>, word: Int, bits: UInt64, skip: Int) {
            self.words = words; w = word; x = bits
            for _ in 0..<skip { x &= x &- 1 }
        }
        /// The next matching id. The caller must not ask for more than the set holds.
        @inline(__always) mutating func next() -> Int {
            while x == 0 { w += 1; x = words[w] }
            let id = w * 64 + x.trailingZeroBitCount
            x &= x &- 1
            return id
        }
    }

    /// A cursor at the match ranked `lo`; `words` must be the buffer of `self.words`, kept alive by the caller.
    func cursor(at lo: Int, words ptr: UnsafePointer<UInt64>) -> Cursor {
        var a = 0, b = words.count - 1          // last word whose predecessors hold at most `lo` matches
        while a < b {
            let m = (a + b + 1) / 2
            if Int(before[m]) <= lo { a = m } else { b = m - 1 }
        }
        return Cursor(words: ptr, word: a, bits: words[a], skip: lo - Int(before[a]))
    }

    /// The ids ranked `lo..<hi`, ascending (for tests).
    func ids(from lo: Int, to hi: Int) -> [Int32] {
        guard hi > lo else { return [] }
        return words.withUnsafeBufferPointer { wb in
            var c = cursor(at: lo, words: wb.baseAddress!)
            return (lo..<hi).map { _ in Int32(c.next()) }
        }
    }
}

/// Fixed-size "best K" buffer; cheap because almost everything scores below the current floor.
struct TopK {
    let k: Int
    var items: [Hit] = []
    var floor: Int32 = .min
    var floorAt = -1
    init(_ k: Int) { self.k = k; items.reserveCapacity(k) }
    @inline(__always) mutating func push(_ h: Hit) {
        if items.count < k {
            items.append(h)
            if items.count == k { refloor() }
        } else if h.score > floor {
            items[floorAt] = h
            refloor()
        }
    }
    private mutating func refloor() {
        floor = .max
        for (i, h) in items.enumerated() where h.score < floor { floor = h.score; floorAt = i }
    }
}

// MARK: - Apps

struct AppEntry {
    let name: String
    let path: String
    let keys: [(low: [UInt8], orig: [UInt8])]
}

enum AppCatalog {
    static let folders = [
        "/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
        "~/Applications", "/System/Library/CoreServices/Applications",
    ]
    static let extras = ["/System/Library/CoreServices/Finder.app"]
    /// Apps that only open Spotlight (macOS 26's "Apps" is Spotlight's app grid).
    static let hidden: Set<String> = ["/System/Applications/Apps.app"]

    static func scan(aliases: [String: String]) -> [AppEntry] {
        let fm = FileManager.default
        var seen = Set<String>()
        var paths: [String] = []
        func add(_ p: String) {
            if hidden.contains(p) { return }
            let r = (p as NSString).resolvingSymlinksInPath
            if seen.insert(r).inserted { paths.append(p) }
        }
        for f in folders.map(expandTilde) {
            guard let items = try? fm.contentsOfDirectory(atPath: f) else { continue }
            for it in items where !it.hasPrefix(".") {
                let p = f + "/" + it
                if it.hasSuffix(".app") { add(p) }
                else if let sub = try? fm.contentsOfDirectory(atPath: p) { // e.g. "Chrome Apps.localized"
                    for s in sub where s.hasSuffix(".app") { add(p + "/" + s) }
                }
            }
        }
        extras.forEach(add)
        var reverseAliases: [String: [String]] = [
            "system settings": ["System Preferences", "Preferences", "Prefs", "Settings"],
            "activity monitor": ["Task Manager", "top"],
            "terminal": ["Console", "Shell"],
        ]
        for (alias, app) in aliases { reverseAliases[app.lowercased(), default: []].append(alias) }
        return paths.map { p in
            var name = fm.displayName(atPath: p)
            if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
            let stem = ((p as NSString).lastPathComponent as NSString).deletingPathExtension
            var keys: [(low: [UInt8], orig: [UInt8])] = [(Token(name).bytes, Array(name.utf8))]
            let compact = SettingsCatalog.matchKeys(name)
            if compact.count > 1 { keys.append((compact[1], [])) }
            if stem != name { keys.append((Token(stem).bytes, Array(stem.utf8))) }
            for a in reverseAliases[name.lowercased()] ?? [] { keys.append((Token(a).bytes, Array(a.utf8))) }
            return AppEntry(name: name, path: p, keys: keys)
        }
    }
}

// MARK: - Learning

/// Remembers what you opened for what you typed. Typing the same thing (or the start of it)
/// again ranks that item first.
final class Learning {
    private var picks: [String: [String: Double]] = [:]   // query -> path -> weight
    private var uses: [String: Double] = [:]               // path -> weight
    private let file: String

    init() {
        let dir = Config.demoDir.map { $0 + "/.spot" } ?? expandTilde("~/Library/Application Support/Spot")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        file = dir + "/learning.json"
        if let d = FileManager.default.contents(atPath: file),
           let o = try? JSONDecoder().decode([String: [String: [String: Double]]].self, from: d) {
            picks = o["picks"] ?? [:]
            uses = o["uses"]?["all"] ?? [:]
        }
    }

    func record(query: String, path: String) {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        // Newer picks count more: decay the others for this query.
        var m = picks[q] ?? [:]
        for k in m.keys { m[k]! *= 0.8 }
        m[path, default: 0] += 1
        picks[q] = m
        uses[path, default: 0] += 1
        save()
    }

    func reset() {
        picks = [:]; uses = [:]
        save()
    }

    func forget(path: String) {
        for k in picks.keys { picks[k]?.removeValue(forKey: path) }
        uses.removeValue(forKey: path)
        save()
    }

    private func save() {
        let o = ["picks": picks, "uses": ["all": uses]] as [String: Any]
        if let d = try? JSONSerialization.data(withJSONObject: o) { try? d.write(to: URL(fileURLWithPath: file), options: .atomic) }
    }

    /// Paths learned for this query: exact picks and picks made after typing a longer query.
    func candidates(for query: String) -> [String: Int32] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [:] }
        var out: [String: Int32] = [:]
        if let m = picks[q] { for (p, w) in m { out[p] = Int32(min(650, 320 * log2(1 + w))) } }
        if q.count >= 2 {
            for (k, m) in picks where k.count > q.count && k.hasPrefix(q) {
                for (p, w) in m { out[p] = max(out[p] ?? 0, Int32(min(300, 150 * log2(1 + w)))) }
            }
        }
        return out
    }

    func useBonus(_ path: String) -> Int32 {
        guard let u = uses[path] else { return 0 }
        return Int32(min(60, 15 * log2(1 + u)))
    }
}

// MARK: - Calculator

/// Tiny arithmetic parser: + - * / % ^ and parentheses. No NSExpression (it throws ObjC exceptions).
enum Calc {
    static func evaluate(_ s: String) -> Double? {
        let allowed = Set("0123456789.+-*/%^() ,_x×÷")
        guard s.contains(where: { "+-*/%^×÷x".contains($0) }), s.contains(where: \.isNumber),
              s.allSatisfy({ allowed.contains($0) }) else { return nil }
        let c = Array(s.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "×", with: "*").replacingOccurrences(of: "x", with: "*")
            .replacingOccurrences(of: "÷", with: "/").filter { $0 != " " })
        var i = 0
        func peek() -> Character? { i < c.count ? c[i] : nil }
        func number() -> Double? {
            let st = i
            while let ch = peek(), ch.isNumber || ch == "." { i += 1 }
            return st == i ? nil : Double(String(c[st..<i]))
        }
        func atom() -> Double? {
            if peek() == "-" { i += 1; return atom().map { -$0 } }
            if peek() == "(" {
                i += 1; let v = expr()
                if peek() == ")" { i += 1 }
                return v
            }
            return number()
        }
        func power() -> Double? {
            guard let b = atom() else { return nil }
            if peek() == "^" { i += 1; return power().map { pow(b, $0) } }
            return b
        }
        func term() -> Double? {
            guard var v = power() else { return nil }
            while let op = peek(), "*/%".contains(op) {
                i += 1
                guard let r = power() else { return nil }
                v = op == "*" ? v * r : op == "/" ? v / r : v.truncatingRemainder(dividingBy: r)
            }
            return v
        }
        func expr() -> Double? {
            guard var v = term() else { return nil }
            while let op = peek(), op == "+" || op == "-" {
                i += 1
                guard let r = term() else { return nil }
                v = op == "+" ? v + r : v - r
            }
            return v
        }
        guard let v = expr(), i == c.count, !v.isNaN else { return nil }
        return v
    }

    static func format(_ v: Double) -> String {
        if v.isInfinite { return v > 0 ? "∞" : "-∞" }
        if v == v.rounded() && abs(v) < 1e15 { return String(format: "%.0f", v) }
        let f = NumberFormatter()
        f.maximumFractionDigits = 10; f.minimumFractionDigits = 0; f.usesGroupingSeparator = false
        return f.string(from: v as NSNumber) ?? "\(v)"
    }
}

// MARK: - Engine

/// Owns the index and answers queries. Everything touching the index runs on `queue`.
final class Engine {
    let queue = DispatchQueue(label: "spot.engine", qos: .userInteractive)
    private(set) var config: Config
    private var index = FileIndex.empty()
    private var apps: [AppEntry] = []
    private var settings: [SettingEntry] = []
    let learning = Learning()
    private var streams: [FSEventStreamRef] = []
    private var dirty = false
    private var rebuilding = false
    private var lastRebuildAt: CFAbsoluteTime = 0
    private var rescanReason = ""
    private var lockFD: Int32 = -1
    private var cache: (gen: Int, others: [[UInt8]], last: [UInt8], set: MatchSet)?
    private var folderTables: [[UInt8]: (gen: Int, table: [UInt8])] = [:]

    /// Folders only, numbered in id order, so a per-word table needs one byte per folder (120k) rather than
    /// one per entry (1.5M). `ordinal(of:)` turns a folder's entry id into its number.
    private struct DirRank {
        let bits: [UInt64]
        let before: [UInt32]
        let ids: [Int32]
        init(_ idx: FileIndex) {
            let n = idx.count
            var bits = [UInt64](repeating: 0, count: (n + 63) / 64 + 1)
            var ids: [Int32] = []
            let flags = idx.flags.ptr
            for i in 0..<n where flags[i] & EntryFlag.dir != 0 { bits[i >> 6] |= 1 << UInt64(i & 63); ids.append(Int32(i)) }
            var before = [UInt32](repeating: 0, count: bits.count)
            var c: UInt32 = 0
            for (w, x) in bits.enumerated() { before[w] = c; c &+= UInt32(x.nonzeroBitCount) }
            self.bits = bits; self.before = before; self.ids = ids
        }
    }
    private var dirRank: (gen: Int, rank: DirRank)?

    private func rank(_ idx: FileIndex) -> DirRank {
        if let r = dirRank, r.gen == idx.generation { return r.rank }
        let r = DirRank(idx)
        dirRank = (idx.generation, r)
        return r
    }

    /// For a word, one byte per folder: 2 if the folder's name or a parent's has the word at a word start,
    /// 1 if anywhere, 0 if not. One linear pass over folders (parents come before children), then O(1) lookups.
    private func folderTable(_ tok: [UInt8]) -> [UInt8] {
        let idx = index
        if let c = folderTables[tok], c.gen == idx.generation { return c.table }
        let r = rank(idx)
        let n = r.ids.count
        var table = [UInt8](repeating: 0, count: n)
        let m = tok.count
        let low = UnsafePointer(idx.low.ptr)
        let lowOff = UnsafePointer(idx.lowOff.ptr)
        let lowLen = UnsafePointer(idx.lowLen.ptr)
        let flags = UnsafePointer(idx.flags.ptr)
        let parent = UnsafePointer(idx.parent.ptr)
        tok.withUnsafeBufferPointer { q in
            r.ids.withUnsafeBufferPointer { ids in
                table.withUnsafeMutableBufferPointer { tb in
                    let out = tb.baseAddress!
                    // Pass 1 (parallel): does each folder's own name contain the word?
                    let chunks = max(1, min(64, n / 2048))
                    DispatchQueue.concurrentPerform(iterations: chunks) { c in
                        for d in (n * c / chunks)..<(n * (c + 1) / chunks) {
                            let i = Int(ids[d])
                            if flags[i] & EntryFlag.root != 0 { continue }
                            let t = low + Int(lowOff[i]), len = Int(lowLen[i])
                            var k = 0
                            var v: UInt8 = 0
                            while k + m <= len {
                                if t[k] == q[0] && memcmp(t + k, q.baseAddress!, m) == 0 {
                                    if Matcher.boundary(t, nil, k) { v = 2; break }
                                    v = 1
                                }
                                k += 1
                            }
                            out[d] = v
                        }
                    }
                    // Pass 2: inherit from the parent folder (parents always come first).
                    for d in 0..<n {
                        let p = Int(parent[Int(ids[d])])
                        if p >= 0 {
                            let pd = Int(r.before[p >> 6]) + (r.bits[p >> 6] & ((1 << UInt64(p & 63)) &- 1)).nonzeroBitCount
                            if out[pd] > out[d] { out[d] = out[pd] }
                        }
                    }
                }
            }
        }
        if folderTables.count >= 4 { folderTables.removeAll() }  // a few words at most are in play at once
        folderTables[tok] = (idx.generation, table)
        return table
    }
    var onIndexChange: ((String) -> Void)?

    /// Folder holding the index columns (one mapped file each). The older single-file snapshot was `index.bin`.
    static let snapshotPath = ProcessInfo.processInfo.environment["SPOT_INDEX_DIR"]
        ?? Config.demoDir.map { $0 + "/.spot/index.v4" } ?? expandTilde("~/Library/Caches/me.boesen.spot/index.v4")
    static let legacySnapshotPath = (snapshotPath as NSString).deletingLastPathComponent + "/index.bin"
    private static var scratchPath: String { snapshotPath + ".new" }

    /// The window style the launcher was built with (a style change needs a restart).
    let startupStyle: String

    init(config: Config) { self.config = config; startupStyle = config.style }

    /// "1,462,448 files indexed". Call on `queue`.
    var statusLine: String {
        let n = NumberFormatter.localizedString(from: NSNumber(value: index.count - index.deadCount), number: .decimal)
        return "\(n) files indexed"
    }

    /// Call on `queue`.
    var isIndexing: Bool { rebuilding && index.count == 0 }

    var status: String {
        queue.sync { rebuilding && index.count == 0 ? "Indexing files…" : "\(index.count - index.deadCount) files" }
    }

    /// Loads the saved index (instant) and replays file changes since it was saved, or builds one.
    func loadApps() {
        apps = AppCatalog.scan(aliases: config.aliases)
        settings = SettingsCatalog.scan()
    }

    /// The index is edited in place by whoever owns this lock (the running app). Anyone else, such as
    /// `Spot --query` in a terminal, gets a read-only view and must not touch the files.
    private var isWriter: Bool {
        if lockFD >= 0 { return true }
        try? FileManager.default.createDirectory(atPath: (Self.snapshotPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let fd = open(Self.snapshotPath + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return true }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { close(fd); return false }
        lockFD = fd
        return true
    }

    /// Whether this process may change the index (see `isWriter`).
    var ownsIndex: Bool { queue.sync { isWriter } }

    func start(log: Bool = false) {
        queue.sync {
            loadApps()
            let writer = isWriter
            let t0 = CFAbsoluteTimeGetCurrent()
            if let idx = FileIndex.load(from: Self.snapshotPath, fingerprint: config.indexFingerprint) {
                index = idx
                queue.async { idx.prefault() }
                if log { print(String(format: "loaded %d entries in %.0f ms%@", idx.count, (CFAbsoluteTimeGetCurrent() - t0) * 1000, writer ? "" : " (read-only: another Spot owns the index)")) }
                guard writer else { return }
                let age = Date().timeIntervalSince1970 - idx.builtAt
                startWatching(since: idx.lastEventId)
                if age > 7 * 86400 { rebuild() }
            } else {
                rebuild()
            }
        }
    }

    /// Full walk on a background thread; the old index keeps serving until it is swapped in.
    func rebuild(blocking: Bool = false) {
        guard !rebuilding, isWriter else { return }
        rebuilding = true
        let cfg = config
        let work = { [self] in
            let t0 = CFAbsoluteTimeGetCurrent()
            // Written straight into mapped files and saved here, so even a full rebuild stays out of memory.
            let built = FileIndex.build(config: cfg, into: Self.scratchPath)
            let dt = CFAbsoluteTimeGetCurrent() - t0
            let swap = { [self] in
                guard let fresh = built, (try? fresh.install(at: Self.snapshotPath)) != nil else {
                    NSLog("spot: indexing failed (disk full?); keeping the old index")
                    rebuilding = false
                    return
                }
                NSLog("spot: indexed %d entries in %.1f s", fresh.count, dt)
                lastRebuildAt = CFAbsoluteTimeGetCurrent()
                index = fresh
                reset()
                rebuilding = false
                dirty = false
                startWatching(since: fresh.lastEventId)
                onIndexChange?("\(fresh.count) files indexed in \(String(format: "%.1f", dt)) s")
            }
            if blocking { swap() } else { queue.async(execute: swap) }
        }
        if blocking { work() } else { Thread { work() }.start() }
    }

    /// Drops the search caches (they describe one particular index).
    private func reset() { cache = nil; folderTables.removeAll(); dirRank = nil }

    func saveNow() {
        guard dirty, lockFD >= 0 else { return }
        let fp = config.indexFingerprint
        // (Not while a rebuild is writing into the same scratch folder.)
        if !rebuilding, index.deadCount > index.count / 20, let c = index.compacted(into: Self.scratchPath),
           (try? c.save(fingerprint: fp)) != nil, (try? c.install(at: Self.snapshotPath)) != nil {
            index = c
            reset()
        }
        do { try index.save(fingerprint: fp); dirty = false }
        catch { NSLog("spot: save failed: \(error)") }
    }

    private var trimWork: DispatchWorkItem?

    /// The launcher opened: cancel any pending trim and map the index back in before the first keystroke.
    func launcherShown() {
        queue.async { [self] in
            trimWork?.cancel(); trimWork = nil
            index.prefault()
        }
    }

    /// The launcher closed: after a quiet spell, drop the search caches and unmap the index so an idle
    /// Spot holds almost nothing. The files stay in the page cache, so reopening costs a couple of ms.
    func launcherHidden(after delay: TimeInterval = 20) {
        queue.async { [self] in
            trimWork?.cancel()
            let w = DispatchWorkItem { [self] in reset(); index.release(); trimWork = nil }
            trimWork = w
            queue.asyncAfter(deadline: .now() + delay, execute: w)
        }
    }

    func reloadConfig() {
        queue.async { [self] in
            let new = Config.load()
            let reindex = new.indexFingerprint != config.indexFingerprint
            config = new
            apps = AppCatalog.scan(aliases: new.aliases)
            if reindex { rebuild() }
        }
    }

    // MARK: Watching

    private func startWatching(since: UInt64) {
        for s in streams { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s) }
        streams = []
        let std = { (p: String) in (expandTilde(p) as NSString).standardizingPath }
        let inside = { (p: String, dir: String) in p == dir || p.hasPrefix(dir + "/") }
        let watched = Array(Set(config.roots.map(std) + AppCatalog.folders.map(std)))
        let excluded = Array(Set(config.excludePaths.map(std)))
        // Excluded folders are left out of the stream itself, not just ignored when their events
        // arrive. ~/Library alone writes far more than everything else in the home folder (Spot's own
        // index lives there), and the more events a stream carries, the likelier macOS is to drop some
        // and ask for a rescan of the whole root. A root inside an excluded folder (iCloud Drive lives in
        // ~/Library) needs its own stream, since an exclusion covers the whole stream.
        let nested = watched.filter { w in excluded.contains { inside(w, $0) } }
        let outer = watched.filter { !nested.contains($0) }
        for group in [outer, nested] where !group.isEmpty {
            // FSEvents takes at most 8 exclusions; the shortest (widest) ones matter most.
            let excl = excluded.filter { e in group.contains { inside(e, $0) && e != $0 } }
                .sorted { $0.count < $1.count }.prefix(8)
            if let s = makeStream(group, excluding: Array(excl), since: since) { streams.append(s) }
        }
    }

    private func makeStream(_ paths: [String], excluding: [String], since: UInt64) -> FSEventStreamRef? {
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, n, paths, flags, ids in
            let me = Unmanaged<Engine>.fromOpaque(info!).takeUnretainedValue()
            let ps = unsafeBitCast(paths, to: NSArray.self) as! [String]
            me.handle(ps, Array(UnsafeBufferPointer(start: flags, count: n)), Array(UnsafeBufferPointer(start: ids, count: n)))
        }
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        guard let s = FSEventStreamCreate(nil, cb, &ctx, paths as CFArray,
                                          since == 0 ? FSEventStreamEventId(kFSEventStreamEventIdSinceNow) : since,
                                          0.3, flags) else { return nil }
        if !excluding.isEmpty && !FSEventStreamSetExclusionPaths(s, excluding as CFArray) {
            NSLog("spot: FSEvents refused the exclusions %@", excluding)
        }
        FSEventStreamSetDispatchQueue(s, queue)
        FSEventStreamStart(s)
        return s
    }

    private func handle(_ paths: [String], _ flags: [FSEventStreamEventFlags], _ ids: [FSEventStreamEventId]) {
        var dirs: [Int32: (String, Bool)] = [:]
        var appsChanged = false
        let appFolders = AppCatalog.folders.map(expandTilde)
        for (k, raw) in paths.enumerated() {
            let f = Int(flags[k])
            if ids[k] > index.lastEventId { index.lastEventId = ids[k] }
            if f & kFSEventStreamEventFlagHistoryDone != 0 { continue }
            if f & (kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagEventIdsWrapped) != 0 { rebuild(); return }
            let p = raw.hasSuffix("/") && raw.count > 1 ? String(raw.dropLast()) : raw
            if appFolders.contains(where: { p == $0 || p.hasPrefix($0 + "/") && !p.dropFirst($0.count + 1).contains("/") }) {
                appsChanged = true
            }
            let recursive = f & (kFSEventStreamEventFlagMustScanSubDirs) != 0
            if recursive {
                // Why macOS lost track: Spot fell behind (user), the kernel queue overflowed (kernel),
                // or neither (history replay coalesced, or the folder changed too much to list).
                rescanReason = f & kFSEventStreamEventFlagUserDropped != 0 ? "Spot fell behind and events were dropped"
                    : f & kFSEventStreamEventFlagKernelDropped != 0 ? "the kernel dropped events under heavy file activity"
                    : "no drop flag; replayed history or a coalesced change"
                NSLog("spot: rescan requested for %@: %@ (flags 0x%x, event %llu)", p, rescanReason, f, ids[k])
            }
            if let id = index.dirId(p) {
                let r = recursive || (dirs[id]?.1 ?? false)
                dirs[id] = (p, r)
            }
        }
        if appsChanged { apps = AppCatalog.scan(aliases: config.aliases) }
        guard !dirs.isEmpty, !rebuilding else { return }
        // "Rescan everything below here" (FSEvents dropped events, often for a whole root under heavy
        // churn) would mean re-walking a big tree on this queue, and every search waits on this queue.
        // A rebuild runs on its own thread while the current index keeps answering.
        if dirs.values.contains(where: { $0.1 }) {
            // A fresh walk already saw everything; a replayed request from just before it would only loop.
            if CFAbsoluteTimeGetCurrent() - lastRebuildAt < 30 { return }
            NSLog("spot: FSEvents asked for a recursive rescan of %@ (%@); rebuilding in the background",
                  dirs.values.first { $0.1 }!.0, rescanReason)
            rebuild()
            return
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        apply(dirs)
        let dt = CFAbsoluteTimeGetCurrent() - t0
        if dt > 0.1 { NSLog("spot: applying changes in %d folders took %.0f ms", dirs.count, dt * 1000) }
    }

    /// Re-lists changed folders and patches the index in place.
    private func apply(_ dirs: [Int32: (String, Bool)]) {
        let idx = index
        var children: [Int32: [String: Int32]] = [:]
        for d in dirs.keys { children[d] = [:] }
        for i in 0..<idx.count where idx.flags[i] & EntryFlag.dead == 0 {
            let p = idx.parent[i]
            if p >= 0, children[p] != nil { children[p]![idx.name(Int32(i))] = Int32(i) }
        }
        let rules = WalkRules(config)
        var firstDead = Int32.max
        var toWalk: [(String, Int32)] = []
        let buf = UnsafeMutableRawPointer.allocate(byteCount: 256 * 1024, alignment: 16)
        defer { buf.deallocate() }
        func kill(_ id: Int32) {
            if idx.flags[Int(id)] & EntryFlag.dead != 0 { return }
            if idx.flags[Int(id)] & EntryFlag.dir != 0 { idx.removeDir(id) }
            idx.flags[Int(id)] |= EntryFlag.dead
            idx.deadCount += 1
            firstDead = min(firstDead, id)
        }
        for (dirId, (path, recursive)) in dirs where idx.isLive(dirId) {
            var existing = children[dirId] ?? [:]
            var isDir: ObjCBool = false
            if !FileManager.default.fileExists(atPath: path, isDirectory: &isDir) || !isDir.boolValue {
                if idx.flags[Int(dirId)] & EntryFlag.root == 0 { kill(dirId) }
                continue
            }
            if recursive {
                existing.values.forEach(kill)
                existing = [:]
            }
            var fresh: [(String, UInt8, UInt32, String?)] = []
            _ = listDirectory(path, buffer: buf, size: 256 * 1024) { name, type, mt in
                guard let (f, dp) = rules.classify(name, type: type, in: path) else { return }
                fresh.append((String(decoding: name, as: UTF8.self), f, mt, dp))
            }
            for (name, f, mt, dp) in fresh {
                if let id = existing.removeValue(forKey: name) {
                    let kind = EntryFlag.dir | EntryFlag.package
                    if idx.flags[Int(id)] & kind == f & kind { idx.mtime[Int(id)] = mt; continue }
                    kill(id)
                }
                let id = Array(name.utf8).withUnsafeBufferPointer { idx.append(name: $0, parent: dirId, flags: f, mtime: mt) }
                if let dp = dp { idx.addDir(dp, id); toWalk.append((dp, id)) }
            }
            existing.values.forEach(kill)
        }
        if firstDead != .max { idx.propagateDeath(from: firstDead) }
        if !toWalk.isEmpty { Walker(index: idx, rules: rules).run(toWalk, threads: 4) }
        idx.generation += 1
        dirty = true
    }

    // MARK: Search

    /// Must run on `queue`.
    func search(_ raw: String, limit: Int = 9) -> [Item] {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return [] }
        if text.hasPrefix("/") || text.hasPrefix("~/") || text == "~" { return browse(text, limit: limit) }

        var out: [Item] = []
        if let v = Calc.evaluate(text) {
            out.append(Item(kind: .calc, title: Calc.format(v), subtitle: "\(text) — ↩ copies", path: Calc.format(v), score: 5000))
        }
        let parts = text.lowercased().split(separator: " ").map { Token(String($0)) }.filter { !$0.bytes.isEmpty }
        guard let last = parts.last else { return out }
        let learned = learning.candidates(for: text)
        var seen = Set<String>()

        // Apps: every word must match the name.
        let whole = Token(text)
        for a in apps {
            var best: Int32 = -1
            for key in a.keys { best = max(best, Matcher.rank(whole.bytes, key.low, orig: key.orig)) }
            let minQ: Int32 = whole.bytes.count == 1 ? 740 : 300
            guard best >= minQ else { continue }
            var score = best + (best >= 580 ? 260 : 120)
            score += (learned[a.path] ?? 0) + learning.useBonus(a.path)
            out.append(Item(kind: .app, title: a.name, subtitle: a.path.hasPrefix("/System/Library") ? "System app" : "Application", path: a.path, score: score))
            seen.insert(a.path)
        }

        // System Settings: panes by name, then sections, then the words Settings indexes them under.
        // Always below a matching app; at most three rows.
        var settingHits: [Item] = []
        let minSetting: Int32 = whole.bytes.count == 1 ? 900 : whole.bytes.count == 2 ? 740 : 300
        for e in settings {
            var s = e.keys.map { Matcher.rank(whole.bytes, $0) }.max() ?? -1
            // Panes may match fuzzily or with a typo; sections ("True Tone") need the words themselves.
            let floor = e.isPane ? max(minSetting, 400) : max(minSetting, 580)
            if s >= floor { s += e.isPane ? 170 : 110 }
            else if whole.bytes.count >= 3 {
                var kw: Int32 = -1
                for k in e.keywords { kw = max(kw, Matcher.rank(whole.bytes, k)); if kw >= 900 { break } }
                // A whole indexed word or phrase only; a keyword that merely starts with the
                // query ("cale" → "calendar" under Internet Accounts) is noise.
                guard kw >= 980 || (text.contains(" ") && kw >= 860) else { continue }
                // A whole indexed phrase ("Dark Mode" → Appearance) is nearly as good as the title.
                // A single indexed word ("downloads") stays below a real file or folder of that name.
                let phrase = text.contains(" ") && kw >= 860
                s = (phrase ? kw + 40 : kw - 120) + (e.isPane ? 30 : 0)
            } else { continue }
            s += (learned[e.url + "#" + e.title] ?? 0)
            settingHits.append(Item(kind: .setting, title: e.title, subtitle: e.isPane ? "System Settings" : "System Settings › \(e.pane)",
                                    path: e.url + "#" + e.title, score: s))
        }
        settingHits.sort { $0.score > $1.score }
        out += settingHits.prefix(3)

        // Files.
        var hits = searchFiles(others: parts.dropLast().map(\.bytes), last: last, limit: 60)
        if hits.count < 5 && parts.count == 1 && last.bytes.count >= 5 {
            let seenIds = Set(hits.map(\.id))
            hits += typoFiles(last, limit: 20).filter { !seenIds.contains($0.id) }
        }
        let idx = index
        for h in hits {
            let path = idx.path(h.id)
            if seen.contains(path) || path.hasSuffix(".app") && apps.contains(where: { $0.path == path }) { continue }
            seen.insert(path)
            let isDir = idx.flags[Int(h.id)] & EntryFlag.dir != 0
            let score = h.score + (learned[path] ?? 0) + learning.useBonus(path)
            out.append(Item(kind: isDir ? .folder : .file, title: idx.name(h.id),
                            subtitle: abbreviateHome((path as NSString).deletingLastPathComponent), path: path, score: score))
        }

        // Learned picks that the index ranked too low (or doesn't contain).
        for (path, bonus) in learned where !seen.contains(path) && !AppCatalog.hidden.contains(path) {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            let name = (path as NSString).lastPathComponent
            let t = Token(name)
            let q = t.bytes.withUnsafeBufferPointer { tb in last.bytes.withUnsafeBufferPointer { Matcher.score($0, tb.baseAddress!, tb.count, nil) } }
            out.append(Item(kind: path.hasSuffix(".app") ? .app : isDir.boolValue ? .folder : .file,
                            title: path.hasSuffix(".app") ? (name as NSString).deletingPathExtension : name,
                            subtitle: abbreviateHome((path as NSString).deletingLastPathComponent),
                            path: path, score: max(q, 300) + bonus))
        }

        // Spot's own commands, only when asked for by name.
        let commands = [("Preferences", "prefs"), ("Settings", "prefs"), ("Setup", "setup"), ("Rebuild Index", "rebuild"),
                        ("Edit Config", "config"), ("Reload Config", "reload"), ("Quit Spot", "quit")]
        if text.count >= 3 {
            var shown = Set<String>()
            for (title, id) in commands {
                let t = Token("Spot " + title)
                let q = t.bytes.withUnsafeBufferPointer { tb in whole.bytes.withUnsafeBufferPointer { Matcher.score($0, tb.baseAddress!, tb.count, nil) } }
                if q >= 580, shown.insert(id).inserted {
                    out.append(Item(kind: .command, title: "Spot: " + title, subtitle: "Command", path: id, score: q))
                }
            }
        }

        out.sort { $0.score > $1.score }
        // At most two results with the same name, so copies of one tree don't fill the list.
        var perName: [String: Int] = [:]
        out = out.filter { it in
            guard it.kind == .file || it.kind == .folder else { return true }
            let k = it.title.lowercased()
            perName[k, default: 0] += 1
            return perName[k]! <= 2
        }
        return Array(out.prefix(limit))
    }

    /// Scans every name in parallel. Narrows from the previous result while you keep typing.
    func searchFiles(others: [[UInt8]], last: Token, limit: Int) -> [Hit] {
        let idx = index
        guard idx.count > 0 else { return [] }
        var source: MatchSet? = nil
        if let c = cache, c.gen == idx.generation, c.others == others, !c.last.isEmpty, last.bytes.starts(with: c.last) {
            source = c.set
        }
        let total = source?.count ?? idx.count
        let chunks = max(1, min(128, total / 8192))
        var tops = [TopK](repeating: TopK(limit), count: chunks)
        // Matches are recorded as bits. A chunk writes the words it owns outright and reports its first and
        // last word, which a neighbour may share, to be merged afterwards.
        var words = [UInt64](repeating: 0, count: (idx.count + 63) / 64 + 1)
        var edges = [(head: Int, headBits: UInt64, tail: Int, tailBits: UInt64)](repeating: (-1, 0, -1, 0), count: chunks)
        let now = UInt32(Date().timeIntervalSince1970)
        let q = last.bytes
        let qmask = last.mask
        let minQ: Int32 = q.count == 1 ? 740 : 330
        let othersTok = others
        let tableArrays = others.map(folderTable)
        let tables = tableArrays.map { $0.withUnsafeBufferPointer { $0.baseAddress! } }
        let dirs = others.isEmpty ? nil : rank(idx)
        let dirBits = dirs?.bits.withUnsafeBufferPointer { $0.baseAddress } ?? nil
        let dirBefore = dirs?.before.withUnsafeBufferPointer { $0.baseAddress } ?? nil
        let joinedBytes = (others + [q]).joined().map { $0 }
        let joined = joinedBytes.withUnsafeBufferPointer { UnsafeBufferPointer(start: $0.baseAddress!, count: $0.count) }
        let othersPtrs = others.map { a in a.withUnsafeBufferPointer { UnsafeBufferPointer(start: $0.baseAddress!, count: $0.count) } }
        defer { withExtendedLifetime(tableArrays) {}; withExtendedLifetime(joinedBytes) {}; withExtendedLifetime(dirs) {} }

        // Arrays are not mutated while we're on `queue`, so raw pointers are safe for the scan.
        let low = UnsafePointer(idx.low.ptr), orig = UnsafePointer(idx.orig.ptr)
        let sameAsLow = FileIndex.sameAsLow
        let lowOff = UnsafePointer(idx.lowOff.ptr)
        let lowLen = UnsafePointer(idx.lowLen.ptr)
        let origOff = UnsafePointer(idx.origOff.ptr)
        let origLen = UnsafePointer(idx.origLen.ptr)
        let mask = UnsafePointer(idx.mask.ptr)
        let flags = UnsafePointer(idx.flags.ptr)
        let mtime = UnsafePointer(idx.mtime.ptr)
        let depth = UnsafePointer(idx.depth.ptr)
        let parent = UnsafePointer(idx.parent.ptr)
        let src = source
        let srcWords: UnsafePointer<UInt64>? = src?.words.withUnsafeBufferPointer { $0.baseAddress }   // `src` keeps it alive

        q.withUnsafeBufferPointer { qb in
            tops.withUnsafeMutableBufferPointer { topsB in
                words.withUnsafeMutableBufferPointer { wordsB in
                  edges.withUnsafeMutableBufferPointer { edgesB in
                    let wordsP = wordsB.baseAddress!
                    DispatchQueue.concurrentPerform(iterations: chunks) { c in
                        let lo = total * c / chunks, hi = total * (c + 1) / chunks
                        var top = TopK(limit)
                        var cursor = src?.cursor(at: lo, words: srcWords!)
                        var curWord = -1, curBits: UInt64 = 0
                        var headWord = -1, headBits: UInt64 = 0
                        for k in lo..<hi {
                            let i = cursor == nil ? k : cursor!.next()
                            let fl = flags[i]
                            if fl & (EntryFlag.dead | EntryFlag.root) != 0 { continue }
                            if mask[i] & qmask != qmask { continue }
                            let t = low + Int(lowOff[i]), n = Int(lowLen[i])
                            if !Matcher.isSubsequence(qb, t, n) { continue }
                            // Entries that pass the cheap test are remembered (as bits) to narrow the next keystroke.
                            let wi = i >> 6
                            if wi != curWord {
                                if curWord >= 0 { if headWord < 0 { headWord = curWord; headBits = curBits } else { wordsP[curWord] = curBits } }
                                curWord = wi; curBits = 0
                            }
                            curBits |= 1 << UInt64(i & 63)
                            let oo = origOff[i]
                            // A name that is already folded has no capitals, so it has no camelCase humps to find either.
                            let o: UnsafePointer<UInt8>? = origLen[i] == lowLen[i] && oo != sameAsLow ? orig + Int(oo) : nil
                            let quality = Matcher.score(qb, t, n, o)
                            if quality < minQ { continue }
                            var s = quality
                            if !othersTok.isEmpty {
                                // "read me": either the words run together in the name ("README"),
                                // or each earlier word names a parent folder ("tmp spot").
                                var ok = true
                                var bonus: Int32 = 0
                                let p = parent[i]
                                for w in 0..<othersPtrs.count {
                                    // `tables` hold one byte per folder, numbered by `DirRank`.
                                    let level = p >= 0 ? tables[w][Int(dirBefore![Int(p) >> 6]) + Int((dirBits![Int(p) >> 6] & ((1 << UInt64(Int(p) & 63)) &- 1)).nonzeroBitCount)] : 0
                                    if level > 0 { bonus += level == 2 ? 70 : 35; continue }
                                    if Matcher.isSubsequence(othersPtrs[w], t, n) && Matcher.score(othersPtrs[w], t, n, o) >= 330 { bonus += 30; continue }
                                    ok = false; break
                                }
                                let together = Matcher.isSubsequence(joined, t, n) ? Matcher.score(joined, t, n, o) : -1
                                if together >= 580 { s = max(s + bonus, together + 60) }
                                else if ok { s += bonus }
                                else { continue }
                            }
                            if fl & EntryFlag.dir != 0 { s += 12 }
                            let mt = mtime[i]
                            if mt > 0 && now > mt {
                                let age = now - mt
                                s += age < 86_400 ? 45 : age < 604_800 ? 30 : age < 2_592_000 ? 18 : age < 31_536_000 ? 6 : 0
                            }
                            s -= Int32(min(Int(depth[i]) * 7, 84))
                            top.push(Hit(id: Int32(i), score: s))
                        }
                        topsB[c] = top
                        edgesB[c] = (headWord, headBits, curWord, curBits)
                    }
                  }
                }
            }
        }
        for e in edges {
            if e.head >= 0 { words[e.head] |= e.headBits }
            if e.tail >= 0 { words[e.tail] |= e.tailBits }
        }
        cache = (idx.generation, others, q, MatchSet(words: words))
        var all = tops.flatMap(\.items)
        all.sort { $0.score > $1.score || ($0.score == $1.score && $0.id < $1.id) }
        return Array(all.prefix(limit))
    }

    @inline(__always) static func contains(_ q: UnsafeBufferPointer<UInt8>, _ t: UnsafePointer<UInt8>, _ n: Int) -> Bool {
        let m = q.count
        if m > n { return false }
        var k = 0
        while k <= n - m { if t[k] == q[0] && memcmp(t + k, q.baseAddress!, m) == 0 { return true }; k += 1 }
        return false
    }

    /// Second pass for misspellings ("calnedar", "screenshto"). Only runs when the normal pass
    /// found little, and only checks names that contain nearly all the query's letters.
    func typoFiles(_ last: Token, limit: Int) -> [Hit] {
        let idx = index
        let total = idx.count
        guard total > 0 else { return [] }
        let q = last.bytes
        let maxMissing = q.count >= 8 ? 2 : 1
        let chunks = max(1, min(128, total / 8192))
        var tops = [TopK](repeating: TopK(limit), count: chunks)
        let now = UInt32(Date().timeIntervalSince1970)
        let qmask = last.mask
        let low = UnsafePointer(idx.low.ptr)
        let lowOff = UnsafePointer(idx.lowOff.ptr)
        let lowLen = UnsafePointer(idx.lowLen.ptr)
        let mask = UnsafePointer(idx.mask.ptr)
        let flags = UnsafePointer(idx.flags.ptr)
        let mtime = UnsafePointer(idx.mtime.ptr)
        let depth = UnsafePointer(idx.depth.ptr)
        q.withUnsafeBufferPointer { qb in
            tops.withUnsafeMutableBufferPointer { topsB in
                DispatchQueue.concurrentPerform(iterations: chunks) { c in
                    var top = TopK(limit)
                    for i in (total * c / chunks)..<(total * (c + 1) / chunks) {
                        let fl = flags[i]
                        if fl & (EntryFlag.dead | EntryFlag.root) != 0 { continue }
                        if (qmask & ~mask[i]).nonzeroBitCount > maxMissing { continue }
                        let t = low + Int(lowOff[i]), n = Int(lowLen[i])
                        if n + maxMissing < qb.count { continue }
                        let quality = Matcher.typo(qb, t, n)
                        if quality < 0 { continue }
                        var s = quality
                        if fl & EntryFlag.dir != 0 { s += 12 }
                        let mt = mtime[i]
                        if mt > 0 && now > mt && now - mt < 2_592_000 { s += 18 }
                        s -= Int32(min(Int(depth[i]) * 7, 84))
                        top.push(Hit(id: Int32(i), score: s))
                    }
                    topsB[c] = top
                }
            }
        }
        var all = tops.flatMap(\.items)
        all.sort { $0.score > $1.score }
        return Array(all.prefix(limit))
    }

    /// A non-last query word must appear in the file name or in a parent folder's name.
    @inline(__always)
    static func pathBonus(_ tok: [UInt8], _ i: Int, _ low: UnsafePointer<UInt8>, _ lowOff: UnsafePointer<UInt32>,
                          _ lowLen: UnsafePointer<UInt8>, _ parent: UnsafePointer<Int32>, _ flags: UnsafePointer<UInt8>) -> Int32 {
        var j = Int32(i)
        var first = true
        while j >= 0 {
            if flags[Int(j)] & EntryFlag.root != 0 { break }
            let t = low + Int(lowOff[Int(j)]), n = Int(lowLen[Int(j)])
            let m = tok.count
            if m <= n {
                let hit: Int32 = tok.withUnsafeBufferPointer { q -> Int32 in
                    var k = 0
                    while k <= n - m {
                        if t[k] == q[0] && memcmp(t + k, q.baseAddress!, m) == 0 {
                            return Matcher.boundary(t, nil, k) ? 70 : 35
                        }
                        k += 1
                    }
                    return -1
                }
                if hit >= 0 { return first ? hit / 2 : hit }
            }
            first = false
            j = parent[Int(j)]
        }
        return -1
    }

    /// "~/Docu/sc" style browsing: lists one folder and filters by the last segment.
    func browse(_ text: String, limit: Int) -> [Item] {
        let expanded = expandTilde(text)
        let dir: String, filter: String
        if text.hasSuffix("/") || text == "~" { dir = expanded; filter = "" }
        else { dir = (expanded as NSString).deletingLastPathComponent; filter = (expanded as NSString).lastPathComponent }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
        let tok = Token(filter)
        var out: [Item] = []
        for n in names where filter.hasPrefix(".") || !n.hasPrefix(".") {
            let t = Token(n)
            var q: Int32 = 500
            if !tok.bytes.isEmpty {
                q = t.bytes.withUnsafeBufferPointer { tb in tok.bytes.withUnsafeBufferPointer { Matcher.score($0, tb.baseAddress!, tb.count, nil) } }
                if q < 300 { continue }
            }
            let p = (dir as NSString).appendingPathComponent(n)
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: p, isDirectory: &isDir)
            let isApp = n.hasSuffix(".app")
            out.append(Item(kind: isApp ? .app : isDir.boolValue ? .folder : .file, title: n,
                            subtitle: abbreviateHome(dir), path: p, score: q + (isDir.boolValue ? 5 : 0)))
        }
        out.sort { $0.score != $1.score ? $0.score > $1.score : $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        return Array(out.prefix(limit))
    }
}

// MARK: - Content search

/// Streams ripgrep matches for "'query". The process is killed as soon as the query changes.
final class ContentSearch {
    private var proc: Process?
    private let rg: String? = ["/opt/homebrew/bin/rg", "/usr/local/bin/rg"].first { FileManager.default.isExecutableFile(atPath: $0) }

    var available: Bool { rg != nil }

    func cancel() { if let p = proc, p.isRunning { p.terminate() }; proc = nil }

    func run(_ pattern: String, config: Config, onResults: @escaping ([Item], Bool) -> Void) {
        cancel()
        guard let rg = rg, !pattern.isEmpty else { onResults([], true); return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: rg)
        var args = ["--files-with-matches", "--ignore-case", "--fixed-strings", "--no-messages",
                    "--max-filesize", "4M", "--threads", "8"]
        for n in config.excludeNames { args += ["-g", "!\(n)/"] }
        args += ["-e", pattern, "--"]
        args += config.roots.map(expandTilde).filter { $0 != NSHomeDirectory() }
        // Home is searched folder by folder so ~/Library stays out.
        if config.roots.map(expandTilde).contains(NSHomeDirectory()) {
            let excluded = Set(config.excludePaths.map(expandTilde))
            let kids = (try? FileManager.default.contentsOfDirectory(atPath: NSHomeDirectory())) ?? []
            args += kids.filter { !$0.hasPrefix(".") }.map { NSHomeDirectory() + "/" + $0 }.filter { !excluded.contains($0) }
        }
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        var found: [Item] = []
        var buffer = Data()
        pipe.fileHandleForReading.readabilityHandler = { [weak p] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; DispatchQueue.main.async { onResults(found, true) }; return }
            buffer.append(d)
            var lines: [String] = []
            while let nl = buffer.firstIndex(of: 10) {
                lines.append(String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self))
                buffer.removeSubrange(buffer.startIndex...nl)
            }
            for l in lines where found.count < 9 {
                found.append(Item(kind: .content, title: (l as NSString).lastPathComponent,
                                  subtitle: abbreviateHome((l as NSString).deletingLastPathComponent), path: l, score: 0))
            }
            let snapshot = found
            DispatchQueue.main.async { onResults(snapshot, false) }
            if found.count >= 9 { p?.terminate() }
        }
        do { try p.run(); proc = p } catch { onResults([], true) }
    }
}
