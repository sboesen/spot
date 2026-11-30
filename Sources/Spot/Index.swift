import Foundation
import Darwin

enum EntryFlag {
    static let dir: UInt8 = 1
    static let dead: UInt8 = 2
    static let root: UInt8 = 4
    static let package: UInt8 = 8
}

/// Bit set of characters in a lowercase name, used to reject non-matches before any byte comparison.
@inline(__always) func charBit(_ c: UInt8) -> UInt32 {
    if c >= 97 && c <= 122 { return 1 << UInt32(c - 97) }
    if c >= 48 && c <= 57 { return 1 << UInt32(26 + (c - 48) % 6) }
    return 0
}

@inline(__always) func lowerASCII(_ c: UInt8) -> UInt8 { (c >= 65 && c <= 90) ? c | 0x20 : c }

/// Folds a non-ASCII name: lowercase, strip diacritics, decomposed (matches how queries are folded).
func foldUnicode(_ s: String) -> [UInt8] {
    Array(s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        .decomposedStringWithCanonicalMapping.utf8)
}

/// Flat, struct-of-arrays index of every file and folder under the roots.
/// Entry ids are positions; a child's id is always greater than its parent's.
final class FileIndex {
    var orig: [UInt8] = []      // names as on disk
    var low: [UInt8] = []       // folded names, what queries match against
    var origOff: [UInt32] = []
    var origLen: [UInt8] = []
    var lowOff: [UInt32] = []
    var lowLen: [UInt8] = []
    var parent: [Int32] = []
    var mtime: [UInt32] = []
    var flags: [UInt8] = []
    var mask: [UInt32] = []
    var depth: [UInt8] = []
    var dirIds: [String: Int32] = [:]
    var deadCount = 0
    var lastEventId: UInt64 = 0
    var builtAt: Double = 0
    /// Bumped whenever entries change, so cached incremental searches are dropped.
    var generation = 0

    var count: Int { parent.count }

    func reserve(_ n: Int) {
        for a in [\FileIndex.origOff, \FileIndex.lowOff] { self[keyPath: a].reserveCapacity(n) }
        parent.reserveCapacity(n); mtime.reserveCapacity(n); flags.reserveCapacity(n)
        mask.reserveCapacity(n); depth.reserveCapacity(n); origLen.reserveCapacity(n); lowLen.reserveCapacity(n)
        orig.reserveCapacity(n * 20); low.reserveCapacity(n * 20)
    }

    @discardableResult
    func append(name: UnsafeBufferPointer<UInt8>, parent p: Int32, flags f: UInt8, mtime t: UInt32) -> Int32 {
        let id = Int32(parent.count)
        let n = min(name.count, 255)
        origOff.append(UInt32(orig.count)); origLen.append(UInt8(n))
        orig.append(contentsOf: UnsafeBufferPointer(rebasing: name[0..<n]))
        lowOff.append(UInt32(low.count))
        var ascii = true
        for i in 0..<n where name[i] >= 0x80 { ascii = false; break }
        var m: UInt32 = 0
        if ascii {
            for i in 0..<n { let c = lowerASCII(name[i]); low.append(c); m |= charBit(c) }
            lowLen.append(UInt8(n))
        } else {
            var folded = foldUnicode(String(decoding: UnsafeBufferPointer(rebasing: name[0..<n]), as: UTF8.self))
            if folded.count > 255 { folded = Array(folded[0..<255]) }
            for c in folded { m |= charBit(c) }
            low.append(contentsOf: folded); lowLen.append(UInt8(folded.count))
        }
        mask.append(m)
        parent.append(p); mtime.append(t); flags.append(f)
        depth.append(p < 0 ? 0 : min(depth[Int(p)] &+ 1, 255))
        return id
    }

    func name(_ id: Int32) -> String {
        let o = Int(origOff[Int(id)]), n = Int(origLen[Int(id)])
        return orig.withUnsafeBufferPointer { String(decoding: UnsafeBufferPointer(rebasing: $0[o..<o + n]), as: UTF8.self) }
    }

    func path(_ id: Int32) -> String {
        var chain: [Int32] = []
        var i = id
        while i >= 0 { chain.append(i); i = parent[Int(i)] }
        var s = ""
        for (k, c) in chain.reversed().enumerated() {
            if k > 0 { s += "/" }
            s += name(c)
        }
        return s
    }

    func isLive(_ id: Int32) -> Bool { flags[Int(id)] & EntryFlag.dead == 0 }

    func rebuildDirIds() {
        var map: [String: Int32] = [:]
        map.reserveCapacity(count / 6)
        var paths = [String?](repeating: nil, count: count)
        for i in 0..<count where flags[i] & EntryFlag.dir != 0 && flags[i] & EntryFlag.dead == 0 {
            let p = parent[i]
            let path: String
            if p < 0 { path = name(Int32(i)) }
            else if let pp = paths[Int(p)] { path = pp + "/" + name(Int32(i)) }
            else { continue }
            paths[i] = path
            map[path] = Int32(i)
        }
        dirIds = map
    }

    /// Marks every descendant of a dead entry dead too. Relies on child id > parent id.
    func propagateDeath(from start: Int32) {
        var i = Int(start) + 1
        let n = count
        while i < n {
            let p = parent[i]
            if p >= 0 && flags[i] & EntryFlag.dead == 0 && flags[Int(p)] & EntryFlag.dead != 0 {
                if flags[i] & EntryFlag.dir != 0 { dirIds.removeValue(forKey: path(Int32(i))) }
                flags[i] |= EntryFlag.dead
                deadCount += 1
            }
            i += 1
        }
    }

    /// Drops dead entries and renumbers the rest.
    func compacted() -> FileIndex {
        let out = FileIndex()
        out.reserve(count - deadCount)
        var remap = [Int32](repeating: -1, count: count)
        for i in 0..<count where flags[i] & EntryFlag.dead == 0 {
            let p = parent[i]
            let np: Int32 = p < 0 ? -1 : remap[Int(p)]
            if p >= 0 && np < 0 { continue }
            let o = Int(origOff[i]), n = Int(origLen[i])
            remap[i] = orig.withUnsafeBufferPointer {
                out.append(name: UnsafeBufferPointer(rebasing: $0[o..<o + n]), parent: np, flags: flags[i], mtime: mtime[i])
            }
        }
        out.lastEventId = lastEventId
        out.builtAt = builtAt
        out.rebuildDirIds()
        return out
    }
}

// MARK: - Walking

/// Rules for what gets indexed, precomputed from the config.
struct WalkRules {
    let excludeNames: Set<String>
    let excludePrefixes: [String]
    let excludeSuffixes: [String]
    let excludePaths: Set<String>
    let excludeExts: Set<String>
    let packageExts: Set<String>
    let includeHidden: Bool

    init(_ c: Config) {
        excludeNames = Set(c.excludeNames.filter { !$0.contains("*") })
        excludePrefixes = c.excludeNames.filter { $0.hasSuffix("*") }.map { String($0.dropLast()) }
        excludeSuffixes = c.excludeNames.filter { $0.hasPrefix("*") }.map { String($0.dropFirst()) }
        excludePaths = Set(c.excludePaths.map(expandTilde))
        excludeExts = Set(c.excludeExtensions.map { $0.lowercased() })
        packageExts = Set(c.packageExtensions.map { $0.lowercased() })
        includeHidden = c.includeHidden
    }

    @inline(__always) func ext(_ name: UnsafeBufferPointer<UInt8>) -> String? {
        var i = name.count - 1
        while i > 0 { if name[i] == 46 { break }; i -= 1 }
        if i <= 0 || name.count - i - 1 > 12 { return nil }
        return String(decoding: UnsafeBufferPointer(rebasing: name[(i + 1)...]), as: UTF8.self).lowercased()
    }

    /// Decides whether a directory entry is indexed. Returns its flags and, for folders to descend
    /// into, the folder's full path; nil when the entry is skipped.
    func classify(_ name: UnsafeBufferPointer<UInt8>, type: UInt32, in parentPath: String) -> (UInt8, String?)? {
        if name.isEmpty || (!includeHidden && name[0] == 46) { return nil }
        if type == VDIR {
            let s = String(decoding: name, as: UTF8.self)
            if excludeNames.contains(s) { return nil }
            if excludePrefixes.contains(where: { s.hasPrefix($0) }) || excludeSuffixes.contains(where: { s.hasSuffix($0) }) { return nil }
            let full = parentPath + "/" + s
            if excludePaths.contains(full) { return nil }
            if let e = ext(name), packageExts.contains(e) { return (EntryFlag.package, nil) }
            return (EntryFlag.dir, full)
        }
        if type != VREG && type != VLNK { return nil }
        if let e = ext(name), excludeExts.contains(e) { return nil }
        return (0, nil)
    }
}

private let ATTR_NAME: UInt32 = 0x0000_0001
private let ATTR_OBJTYPE: UInt32 = 0x0000_0008
private let ATTR_MODTIME: UInt32 = 0x0000_0400
private let ATTR_ERROR: UInt32 = 0x2000_0000
private let ATTR_RETURNED: UInt32 = 0x8000_0000
let VREG: UInt32 = 1, VDIR: UInt32 = 2, VLNK: UInt32 = 5

/// Lists one directory with getattrlistbulk: names, types and mtimes in one syscall per batch,
/// without a stat per file. Works on iCloud placeholders without downloading them.
func listDirectory(_ path: String, buffer: UnsafeMutableRawPointer, size: Int,
                   _ body: (UnsafeBufferPointer<UInt8>, _ type: UInt32, _ mtime: UInt32) -> Void) -> Bool {
    let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NONBLOCK)
    if fd < 0 { return false }
    defer { close(fd) }
    var al = attrlist()
    al.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    al.commonattr = ATTR_RETURNED | ATTR_NAME | ATTR_ERROR | ATTR_OBJTYPE | ATTR_MODTIME
    while true {
        let n = getattrlistbulk(fd, &al, buffer, size, 0)
        if n <= 0 { return n == 0 }
        var p = UnsafeRawPointer(buffer)
        for _ in 0..<n {
            let len = p.loadUnaligned(as: UInt32.self)
            var f = p + 4
            let ret = f.loadUnaligned(as: UInt32.self)
            f += 20 // attribute_set_t
            var errored = false
            if ret & ATTR_ERROR != 0 { errored = f.loadUnaligned(as: UInt32.self) != 0; f += 4 }
            var namePtr: UnsafePointer<UInt8>? = nil
            var nameLen = 0
            if ret & ATTR_NAME != 0 {
                let off = f.loadUnaligned(as: Int32.self)
                let l = f.loadUnaligned(fromByteOffset: 4, as: UInt32.self)
                namePtr = (f + Int(off)).assumingMemoryBound(to: UInt8.self)
                nameLen = max(Int(l) - 1, 0)
                f += 8
            }
            var type: UInt32 = 0
            if ret & ATTR_OBJTYPE != 0 { type = f.loadUnaligned(as: UInt32.self); f += 4 }
            var mt: UInt32 = 0
            if ret & ATTR_MODTIME != 0 { mt = UInt32(truncatingIfNeeded: max(f.loadUnaligned(as: Int.self), 0)) }
            if !errored, let np = namePtr, nameLen > 0 {
                body(UnsafeBufferPointer(start: np, count: nameLen), type, mt)
            }
            p += Int(len)
        }
    }
}

/// Parallel breadth-ish walk that appends into a FileIndex.
final class Walker {
    let index: FileIndex
    let rules: WalkRules
    private let cond = NSCondition()
    private let indexLock = NSLock()
    private var stack: [(String, Int32)] = []
    private var active = 0

    init(index: FileIndex, rules: WalkRules) { self.index = index; self.rules = rules }

    /// Walks below each (path, id) pair; the ids must already exist as directory entries.
    func run(_ starts: [(String, Int32)], threads: Int = ProcessInfo.processInfo.activeProcessorCount) {
        stack = starts
        active = 0
        let n = max(1, min(threads, 16))
        let group = DispatchGroup()
        for _ in 0..<n {
            group.enter()
            let t = Thread { [self] in worker(); group.leave() }
            t.qualityOfService = .userInitiated
            t.stackSize = 1 << 20
            t.start()
        }
        group.wait()
    }

    private struct Child { var start: Int; var len: Int; var type: UInt32; var mtime: UInt32 }

    private func worker() {
        let size = 256 * 1024
        let buf = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buf.deallocate() }
        var names: [UInt8] = []
        var kids: [Child] = []
        var newDirs: [(String, Int32)] = []
        while true {
            cond.lock()
            while stack.isEmpty && active > 0 { cond.wait() }
            guard let (path, id) = stack.popLast() else { cond.broadcast(); cond.unlock(); return }
            active += 1
            cond.unlock()

            names.removeAll(keepingCapacity: true)
            kids.removeAll(keepingCapacity: true)
            newDirs.removeAll(keepingCapacity: true)
            _ = listDirectory(path, buffer: buf, size: size) { name, type, mt in
                kids.append(Child(start: names.count, len: name.count, type: type, mtime: mt))
                names.append(contentsOf: name)
            }
            names.withUnsafeBufferPointer { nb in
                var pending: [(Int, UInt8, String?)] = [] // kid index, flags, dir path to descend
                pending.reserveCapacity(kids.count)
                for (k, c) in kids.enumerated() {
                    let name = UnsafeBufferPointer(rebasing: nb[c.start..<c.start + c.len])
                    if let (f, dp) = rules.classify(name, type: c.type, in: path) { pending.append((k, f, dp)) }
                }
                indexLock.lock()
                for (k, f, dirPath) in pending {
                    let c = kids[k]
                    let cid = index.append(name: UnsafeBufferPointer(rebasing: nb[c.start..<c.start + c.len]),
                                           parent: id, flags: f, mtime: c.mtime)
                    if let dp = dirPath { newDirs.append((dp, cid)); index.dirIds[dp] = cid }
                }
                indexLock.unlock()
            }
            cond.lock()
            stack.append(contentsOf: newDirs)
            active -= 1
            cond.broadcast()
            cond.unlock()
        }
    }
}

extension FileIndex {
    /// Builds a fresh index of the configured roots.
    static func build(config: Config) -> FileIndex {
        let idx = FileIndex()
        idx.reserve(2_000_000)
        idx.lastEventId = FSEventsGetCurrentEventId()
        idx.builtAt = Date().timeIntervalSince1970
        var starts: [(String, Int32)] = []
        for r in config.roots {
            let p = (expandTilde(r) as NSString).standardizingPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { continue }
            let id = Array(p.utf8).withUnsafeBufferPointer { idx.append(name: $0, parent: -1, flags: EntryFlag.dir | EntryFlag.root, mtime: 0) }
            idx.dirIds[p] = id
            starts.append((p, id))
        }
        Walker(index: idx, rules: WalkRules(config)).run(starts)
        idx.generation += 1
        return idx
    }
}

// MARK: - Snapshot

extension FileIndex {
    private static let magic: UInt64 = 0x53504F54_49445833 // "SPOTIDX3"

    func save(to path: String, fingerprint: String) throws {
        var d = Data()
        func put<T>(_ v: T) { withUnsafeBytes(of: v) { d.append(contentsOf: $0) } }
        func putArray<T>(_ a: [T]) { put(UInt64(a.count)); a.withUnsafeBytes { d.append(contentsOf: $0) } }
        put(Self.magic)
        putArray(Array(fingerprint.utf8))
        put(lastEventId); put(builtAt)
        putArray(orig); putArray(low); putArray(origOff); putArray(origLen); putArray(lowOff); putArray(lowLen)
        putArray(parent); putArray(mtime); putArray(flags); putArray(mask); putArray(depth)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try d.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    static func load(from path: String, fingerprint: String) -> FileIndex? {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) else { return nil }
        let idx = FileIndex()
        let ok: Bool = d.withUnsafeBytes { raw -> Bool in
            var o = 0
            func get<T>(_: T.Type) -> T? {
                guard o + MemoryLayout<T>.size <= raw.count else { return nil }
                defer { o += MemoryLayout<T>.size }
                return raw.loadUnaligned(fromByteOffset: o, as: T.self)
            }
            func getArray<T>(_: T.Type) -> [T]? {
                guard let n = get(UInt64.self) else { return nil }
                let bytes = Int(n) * MemoryLayout<T>.stride
                guard o + bytes <= raw.count else { return nil }
                defer { o += bytes }
                return [T](unsafeUninitializedCapacity: Int(n)) { buf, c in
                    memcpy(buf.baseAddress!, raw.baseAddress! + o, bytes); c = Int(n)
                }
            }
            guard get(UInt64.self) == magic, let fp = getArray(UInt8.self), fp == Array(fingerprint.utf8),
                  let ev = get(UInt64.self), let bt = get(Double.self),
                  let a = getArray(UInt8.self), let b = getArray(UInt8.self), let c = getArray(UInt32.self),
                  let e = getArray(UInt8.self), let f = getArray(UInt32.self), let g = getArray(UInt8.self),
                  let h = getArray(Int32.self), let i = getArray(UInt32.self), let j = getArray(UInt8.self),
                  let k = getArray(UInt32.self), let l = getArray(UInt8.self) else { return false }
            let n = h.count
            guard [c.count, e.count, f.count, g.count, i.count, j.count, k.count, l.count].allSatisfy({ $0 == n }) else { return false }
            idx.lastEventId = ev; idx.builtAt = bt
            idx.orig = a; idx.low = b; idx.origOff = c; idx.origLen = e; idx.lowOff = f; idx.lowLen = g
            idx.parent = h; idx.mtime = i; idx.flags = j; idx.mask = k; idx.depth = l
            return true
        }
        guard ok else { return nil }
        idx.rebuildDirIds()
        idx.generation = 1
        return idx
    }
}
