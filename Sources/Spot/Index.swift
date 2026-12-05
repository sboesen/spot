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

// MARK: - Mapped storage

/// A growable array that lives in a file mapped MAP_SHARED, not on the heap.
///
/// macOS does not count shared file-backed pages toward a process's memory footprint, and it can drop
/// them under pressure and read them back from the file, so a 100 MB index costs almost nothing.
/// The whole address range is reserved up front, so `ptr` never moves and growing is an `ftruncate`.
/// With no path the column is anonymous memory (used for the empty placeholder index).
///
/// Each column's data starts `stagger * 1088` bytes into its mapping. Mappings land on huge aligned
/// addresses, and a search reads a dozen columns in lockstep; without the stagger they all hit the
/// same cache sets and memory banks and a scan runs 30-70% slower.
final class MappedColumn<T> {
    let ptr: UnsafeMutablePointer<T>
    private let base: UnsafeMutableRawPointer
    private let dataOffset: Int
    private(set) var count = 0
    private(set) var failed = false
    private var capacity: Int
    private let fd: Int32
    private let virtualCount: Int
    private let mappedBytes: Int
    private static var stride: Int { MemoryLayout<T>.stride }

    /// - Parameters:
    ///   - existing: element count of a file saved earlier; nil creates the file empty.
    init?(path: String?, virtualCount: Int, existing: Int? = nil, stagger: Int = 0) {
        let stride = MemoryLayout<T>.stride
        self.virtualCount = virtualCount
        dataOffset = stagger * 1088
        mappedBytes = dataOffset + virtualCount * stride
        var fd: Int32 = -1
        var cap = virtualCount
        if let path = path {
            fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | (existing == nil ? O_TRUNC : 0), 0o644)
            if fd < 0 { return nil }
            var st = stat()
            fstat(fd, &st)
            cap = max(Int(st.st_size) - dataOffset, 0) / stride
            if let n = existing, n > cap { close(fd); return nil }
        }
        let flags = path == nil ? (MAP_PRIVATE | MAP_ANON) : MAP_SHARED
        let p = mmap(nil, mappedBytes, PROT_READ | PROT_WRITE, flags, fd, 0)
        if p == MAP_FAILED { if fd >= 0 { close(fd) }; return nil }
        base = p!
        ptr = (p! + dataOffset).assumingMemoryBound(to: T.self)
        self.fd = fd
        capacity = cap
        count = existing ?? 0
    }

    deinit {
        munmap(base, mappedBytes)
        if fd >= 0 { close(fd) }
    }

    @inline(__always) subscript(i: Int) -> T {
        get { ptr[i] }
        set { ptr[i] = newValue }
    }

    private func ensure(_ need: Int) -> Bool {
        if need <= capacity { return true }
        if failed || need > virtualCount { failed = true; return false }
        let newCap = min(virtualCount, max(need, capacity + capacity / 4, 1 << 14))
        if ftruncate(fd, off_t(dataOffset + newCap * Self.stride)) != 0 { failed = true; return false }
        capacity = newCap
        return true
    }

    @inline(__always) func append(_ v: T) {
        guard ensure(count + 1) else { return }
        ptr[count] = v
        count += 1
    }

    /// Gives back the most recent elements (used when a name turns out to be longer once folded).
    func truncate(to n: Int) { if n <= count { count = n } }

    /// Reserves `n` more elements and returns where they start (nil if the file cannot grow).
    func extend(_ n: Int) -> UnsafeMutablePointer<T>? {
        guard ensure(count + n) else { return nil }
        defer { count += n }
        return ptr + count
    }

    /// Sets the size to exactly `n` zeroed elements (for the hash table).
    func resetZeroed(_ n: Int) {
        guard ensure(n) else { return }
        memset(ptr, 0, max(n, count) * Self.stride)
        count = n
    }

    /// Writes dirty pages to disk and cuts the file to its exact length.
    func flush() {
        if fd < 0 { return }
        if count > 0 { msync(base, dataOffset + count * Self.stride, MS_SYNC) }
        if ftruncate(fd, off_t(dataOffset + count * Self.stride)) == 0 { capacity = count }
    }

    /// Touches one byte per page so the first search after a quiet period is not slowed by page faults.
    func prefault() {
        let page = Int(getpagesize())
        let bytes = count * Self.stride
        let raw = UnsafeRawPointer(ptr)
        var sum: UInt8 = 0
        var o = 0
        while o < bytes { sum &+= raw.load(fromByteOffset: o, as: UInt8.self); o += page }
        if sum == 255 { NSLog("") } // keeps the loads alive
    }

    /// Unmaps this column's pages from the process by mapping the file over itself. The data stays in the
    /// page cache (unlike msync(MS_INVALIDATE), which drops it), so touching it again costs ~2 ms per 90 MB.
    func release() {
        if fd < 0 || count == 0 { return }
        if mmap(base, mappedBytes, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED, fd, 0) == MAP_FAILED {
            NSLog("spot: could not remap an index column: \(String(cString: strerror(errno)))")
        }
    }
}

/// Folder path -> entry id, as an open-addressing table in a mapped file. A slot holds the path's
/// 32-bit hash and `id + 1`; the real path is compared on lookup, so a collision costs one string
/// build and nothing else. Replaces a `[String: Int32]` that held ~120k path strings on the heap.
final class DirTable {
    private let slots: MappedColumn<UInt64>
    private var mask: Int
    private var used = 0                  // non-empty slots, tombstones included
    private static let tomb: UInt32 = 0xFFFF_FFFF

    static func hash(_ s: String) -> UInt32 {
        var h: UInt32 = 2_166_136_261
        for b in s.utf8 { h = (h ^ UInt32(b)) &* 16_777_619 }
        return h
    }
    @inline(__always) private static func slot(_ h: UInt32) -> Int {
        var x = h
        x ^= x >> 16; x = x &* 0x85EB_CA6B; x ^= x >> 13
        return Int(x)
    }
    @inline(__always) private static func pack(_ h: UInt32, _ id: Int32) -> UInt64 {
        UInt64(h) << 32 | UInt64(UInt32(bitPattern: id) &+ 1)
    }

    init?(path: String?, loading: Bool = false) {
        if loading, let path = path {
            let size = ((try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0) - 11 * 1088
            let cap = size / 8
            guard cap >= 16, cap & (cap - 1) == 0, let s = MappedColumn<UInt64>(path: path, virtualCount: 1 << 26, existing: cap, stagger: 11) else { return nil }
            slots = s; mask = cap - 1
            for i in 0..<cap where s[i] != 0 { used += 1 }
        } else {
            guard let s = MappedColumn<UInt64>(path: path, virtualCount: 1 << 26, stagger: 11) else { return nil }
            slots = s
            s.resetZeroed(1 << 16)
            mask = (1 << 16) - 1
        }
    }

    func insert(path: String, id: Int32) { insert(hash: Self.hash(path), id: id) }

    func insert(hash h: UInt32, id: Int32) {
        if (used + 1) * 10 > (mask + 1) * 7 { grow() }
        place(h, id)
    }

    private func place(_ h: UInt32, _ id: Int32) {
        var i = Self.slot(h) & mask
        var tombAt = -1
        while true {
            let s = slots[i]
            if s == 0 { break }
            if UInt32(truncatingIfNeeded: s) == Self.tomb { if tombAt < 0 { tombAt = i } }
            else if s == Self.pack(h, id) { return }
            i = (i + 1) & mask
        }
        if tombAt >= 0 { slots[tombAt] = Self.pack(h, id) } else { slots[i] = Self.pack(h, id); used += 1 }
    }

    func remove(path: String, id: Int32) {
        let h = Self.hash(path)
        let want = Self.pack(h, id)
        var i = Self.slot(h) & mask
        while slots[i] != 0 {
            if slots[i] == want { slots[i] = UInt64(h) << 32 | UInt64(Self.tomb); return }
            i = (i + 1) & mask
        }
    }

    /// Calls `body` with every id stored under this hash until it returns true.
    func forEach(hash h: UInt32, _ body: (Int32) -> Bool) {
        var i = Self.slot(h) & mask
        while true {
            let s = slots[i]
            if s == 0 { return }
            let low = UInt32(truncatingIfNeeded: s)
            if UInt32(truncatingIfNeeded: s >> 32) == h && low != Self.tomb && body(Int32(bitPattern: low &- 1)) { return }
            i = (i + 1) & mask
        }
    }

    /// Every stored (hash, id) pair.
    func forEachLive(_ body: (UInt32, Int32) -> Void) {
        for i in 0...mask {
            let s = slots[i]
            let low = UInt32(truncatingIfNeeded: s)
            if s != 0 && low != Self.tomb { body(UInt32(truncatingIfNeeded: s >> 32), Int32(bitPattern: low &- 1)) }
        }
    }

    private func grow() {
        var live: [UInt64] = []
        live.reserveCapacity(used)
        for i in 0...mask where slots[i] != 0 && UInt32(truncatingIfNeeded: slots[i]) != Self.tomb { live.append(slots[i]) }
        let cap = (live.count + 1) * 10 > (mask + 1) * 4 ? (mask + 1) * 2 : mask + 1
        slots.resetZeroed(cap)
        mask = cap - 1
        used = 0
        for s in live { place(UInt32(truncatingIfNeeded: s >> 32), Int32(bitPattern: UInt32(truncatingIfNeeded: s) &- 1)) }
    }

    func flush() { slots.flush() }
    var failed: Bool { slots.failed }
    func prefault() { slots.prefault() }
    func release() { slots.release() }
}

// MARK: - Index

/// Flat, struct-of-arrays index of every file and folder under the roots, stored in mapped files
/// (one per column) so it does not count against the process's memory. Entry ids are positions;
/// a child's id is always greater than its parent's.
///
/// Folded (lowercase) names are stored densely in `low`, which is what every search scans. The
/// original spelling goes in `orig` only when it differs (names with capitals), so most names exist once.
final class FileIndex {
    private(set) var dir: String?
    private var dirFD: Int32 = -1       // the folder stays reachable through this even if it is renamed
    let low: MappedColumn<UInt8>        // folded names, back to back
    let orig: MappedColumn<UInt8>       // original names that differ from their folded form
    let origOff: MappedColumn<UInt32>   // offset into `orig`, or `sameAsLow` when the name is already folded
    let origLen: MappedColumn<UInt8>
    let lowOff: MappedColumn<UInt32>
    let lowLen: MappedColumn<UInt8>
    let parent: MappedColumn<Int32>
    let mtime: MappedColumn<UInt32>
    let flags: MappedColumn<UInt8>
    let mask: MappedColumn<UInt32>
    let depth: MappedColumn<UInt8>
    let dirs: DirTable
    var deadCount = 0
    var lastEventId: UInt64 = 0
    var builtAt: Double = 0
    /// Bumped whenever entries change, so cached incremental searches are dropped.
    var generation = 0

    var count: Int { parent.count }
    static let sameAsLow = UInt32.max

    private static let maxEntries = 1 << 27

    private init?(dir: String?, counts: (entries: Int, low: Int, orig: Int)?) {
        var serial = 0
        func col<T>(_ n: String, _ virtual: Int, _ existing: Int?) -> MappedColumn<T>? {
            defer { serial += 1 }
            // The placeholder index (no folder) is never filled, so it reserves almost no address space.
            return MappedColumn<T>(path: dir.map { $0 + "/" + n }, virtualCount: dir == nil ? 1 << 12 : virtual, existing: existing, stagger: serial)
        }
        let e = counts?.entries
        guard let a: MappedColumn<UInt8> = col("low", 1 << 32 - 2, counts?.low),
              let a2: MappedColumn<UInt8> = col("orig", 1 << 32 - 2, counts?.orig),
              let b: MappedColumn<UInt32> = col("origOff", Self.maxEntries, e),
              let c: MappedColumn<UInt8> = col("origLen", Self.maxEntries, e),
              let d: MappedColumn<UInt32> = col("lowOff", Self.maxEntries, e),
              let f: MappedColumn<UInt8> = col("lowLen", Self.maxEntries, e),
              let g: MappedColumn<Int32> = col("parent", Self.maxEntries, e),
              let h: MappedColumn<UInt32> = col("mtime", Self.maxEntries, e),
              let i: MappedColumn<UInt8> = col("flags", Self.maxEntries, e),
              let j: MappedColumn<UInt32> = col("mask", Self.maxEntries, e),
              let k: MappedColumn<UInt8> = col("depth", Self.maxEntries, e),
              let t = DirTable(path: dir.map { $0 + "/dirs" }, loading: counts != nil) else { return nil }
        self.dir = dir
        if let d = dir { dirFD = open(d, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        low = a; orig = a2; origOff = b; origLen = c; lowOff = d; lowLen = f; parent = g; mtime = h; flags = i; mask = j; depth = k; dirs = t
    }

    /// An empty index with no files behind it (what the engine holds before the first load).
    static func empty() -> FileIndex { FileIndex(dir: nil, counts: nil)! }

    /// A new index being written into `dir` (replacing whatever is there).
    static func create(in dir: String) -> FileIndex? {
        try? FileManager.default.removeItem(atPath: dir)
        do { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) } catch { return nil }
        return FileIndex(dir: dir, counts: nil)
    }

    deinit { if dirFD >= 0 { close(dirFD) } }

    /// False once any column could not grow (disk full); such an index must be discarded.
    var healthy: Bool {
        !(low.failed || orig.failed || origOff.failed || origLen.failed || lowOff.failed || lowLen.failed || parent.failed
          || mtime.failed || flags.failed || mask.failed || depth.failed || dirs.failed)
    }

    private var columns: [(prefault: () -> Void, release: () -> Void)] {
        [(low.prefault, low.release), (orig.prefault, orig.release), (origOff.prefault, origOff.release), (origLen.prefault, origLen.release),
         (lowOff.prefault, lowOff.release), (lowLen.prefault, lowLen.release), (parent.prefault, parent.release),
         (mtime.prefault, mtime.release), (flags.prefault, flags.release), (mask.prefault, mask.release),
         (depth.prefault, depth.release), (dirs.prefault, dirs.release)]
    }
    /// Maps every page into the process (cheap: they are already in the page cache).
    func prefault() { for c in columns { c.prefault() } }
    /// Unmaps the pages again so an idle Spot's resident size stays small.
    func release() { for c in columns { c.release() } }

    @discardableResult
    func append(name: UnsafeBufferPointer<UInt8>, parent p: Int32, flags f: UInt8, mtime t: UInt32) -> Int32 {
        let id = Int32(parent.count)
        let n = min(name.count, 255)
        var ascii = true, upper = false
        for i in 0..<n {
            let c = name[i]
            if c >= 0x80 { ascii = false; break }
            if c >= 65 && c <= 90 { upper = true }
        }
        var m: UInt32 = 0
        var ll = n
        var differs = upper
        guard let dst = low.extend(n) else { return -1 }   // the folded name; fixed up below for non-ASCII
        let lo = low.count - n
        if ascii {
            for i in 0..<n { let c = lowerASCII(name[i]); dst[i] = c; m |= charBit(c) }
        } else {
            var folded = foldUnicode(String(decoding: UnsafeBufferPointer(rebasing: name[0..<n]), as: UTF8.self))
            if folded.count > 255 { folded = Array(folded[0..<255]) }
            for c in folded { m |= charBit(c) }
            ll = folded.count
            differs = !folded.elementsEqual(UnsafeBufferPointer(rebasing: name[0..<n]))
            // The name does not fit the slot reserved for it: take the real length now.
            if ll != n {
                low.truncate(to: lo)
                guard let d2 = low.extend(ll) else { return -1 }
                for (i, c) in folded.enumerated() { d2[i] = c }
            } else {
                for (i, c) in folded.enumerated() { dst[i] = c }
            }
        }
        var oo = Self.sameAsLow
        if differs {
            guard let d2 = orig.extend(n) else { return -1 }
            d2.update(from: name.baseAddress!, count: n)
            oo = UInt32(orig.count - n)
        }
        origOff.append(oo); origLen.append(UInt8(n))
        lowOff.append(UInt32(lo)); lowLen.append(UInt8(ll))
        mask.append(m)
        parent.append(p); mtime.append(t); flags.append(f)
        depth.append(p < 0 ? 0 : min(depth[Int(p)] &+ 1, 255))
        return id
    }

    /// The name as it is on disk.
    func origBytes(_ i: Int) -> UnsafeBufferPointer<UInt8> {
        let o = origOff[i]
        return UnsafeBufferPointer(start: o == Self.sameAsLow ? low.ptr + Int(lowOff[i]) : orig.ptr + Int(o), count: Int(origLen[i]))
    }

    func name(_ id: Int32) -> String {
        String(decoding: origBytes(Int(id)), as: UTF8.self)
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

    /// The live folder with this full path, if indexed.
    func dirId(_ path: String) -> Int32? {
        var found: Int32?
        let n = count
        dirs.forEach(hash: DirTable.hash(path)) { id in
            guard id >= 0, Int(id) < n, flags[Int(id)] & (EntryFlag.dir | EntryFlag.dead) == EntryFlag.dir, self.path(id) == path else { return false }
            found = id
            return true
        }
        return found
    }

    func addDir(_ path: String, _ id: Int32) { if id >= 0 { dirs.insert(path: path, id: id) } }
    func removeDir(_ id: Int32) { dirs.remove(path: path(id), id: id) }

    /// Marks every descendant of a dead entry dead too. Relies on child id > parent id.
    func propagateDeath(from start: Int32) {
        var i = Int(start) + 1
        let n = count
        while i < n {
            let p = parent[i]
            if p >= 0 && flags[i] & EntryFlag.dead == 0 && flags[Int(p)] & EntryFlag.dead != 0 {
                if flags[i] & EntryFlag.dir != 0 { removeDir(Int32(i)) }
                flags[i] |= EntryFlag.dead
                deadCount += 1
            }
            i += 1
        }
    }

    /// Copies the live entries into a new index in `dir`, renumbered, without holding them in memory.
    func compacted(into dir: String) -> FileIndex? {
        guard let out = FileIndex.create(in: dir) else { return nil }
        var remap = [Int32](repeating: -1, count: count)
        for i in 0..<count where flags[i] & EntryFlag.dead == 0 {
            let p = parent[i]
            let np: Int32 = p < 0 ? -1 : remap[Int(p)]
            if p >= 0 && np < 0 { continue }
            remap[i] = out.append(name: origBytes(i), parent: np, flags: flags[i], mtime: mtime[i])
        }
        dirs.forEachLive { h, id in
            guard id >= 0, Int(id) < remap.count else { return }
            let n = remap[Int(id)]
            if n >= 0 { out.dirs.insert(hash: h, id: n) }
        }
        out.lastEventId = lastEventId
        out.builtAt = builtAt
        out.generation = 1
        return out.healthy ? out : nil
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
        // More than 8 threads is slower (they queue on the index lock and the filesystem) and holds more scratch memory.
        let n = max(1, min(threads, 8))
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

    /// 12 bytes per listed entry: a big folder briefly costs a few MB per thread, not tens.
    private struct Child { var start: UInt32; var mtime: UInt32; var len: UInt16; var type: UInt8 }

    private func worker() {
        let size = 256 * 1024
        let buf = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buf.deallocate() }
        var names: [UInt8] = []
        var kids: [Child] = []
        var keep: [(kid: UInt32, flags: UInt8)] = []   // entries that pass the rules
        var dirPaths: [String] = []                    // paths of the folders among them, in the same order
        var newDirs: [(String, Int32)] = []
        while true {
            cond.lock()
            while stack.isEmpty && active > 0 { cond.wait() }
            guard let (path, id) = stack.popLast() else { cond.broadcast(); cond.unlock(); return }
            active += 1
            cond.unlock()

            names.removeAll(keepingCapacity: true)
            kids.removeAll(keepingCapacity: true)
            keep.removeAll(keepingCapacity: true)
            dirPaths.removeAll(keepingCapacity: true)
            newDirs.removeAll(keepingCapacity: true)
            _ = listDirectory(path, buffer: buf, size: size) { name, type, mt in
                kids.append(Child(start: UInt32(names.count), mtime: mt, len: UInt16(name.count), type: UInt8(truncatingIfNeeded: type)))
                names.append(contentsOf: name)
            }
            names.withUnsafeBufferPointer { nb in
                for (k, c) in kids.enumerated() {
                    let name = UnsafeBufferPointer(rebasing: nb[Int(c.start)..<Int(c.start) + Int(c.len)])
                    if let (f, dp) = rules.classify(name, type: UInt32(c.type), in: path) {
                        keep.append((UInt32(k), f))
                        if let dp = dp { dirPaths.append(dp) }
                    }
                }
                indexLock.lock()
                var d = 0
                for (k, f) in keep {
                    let c = kids[Int(k)]
                    let cid = index.append(name: UnsafeBufferPointer(rebasing: nb[Int(c.start)..<Int(c.start) + Int(c.len)]),
                                           parent: id, flags: f, mtime: c.mtime)
                    if f & EntryFlag.dir != 0 && f & EntryFlag.package == 0 {
                        let dp = dirPaths[d]; d += 1
                        if cid >= 0 { newDirs.append((dp, cid)); index.addDir(dp, cid) }
                    }
                }
                indexLock.unlock()
            }
            // A huge folder must not leave its scratch space allocated for the rest of the walk.
            if names.capacity > 1 << 18 { names = [] }
            if kids.capacity > 1 << 14 { kids = [] }
            if keep.capacity > 1 << 14 { keep = []; dirPaths = [] }
            cond.lock()
            stack.append(contentsOf: newDirs)
            active -= 1
            cond.broadcast()
            cond.unlock()
        }
    }
}

extension FileIndex {
    /// Walks the configured roots into a new index in `dir` and saves it. nil if the disk filled up.
    static func build(config: Config, into dir: String) -> FileIndex? {
        guard let idx = FileIndex.create(in: dir) else { return nil }
        idx.lastEventId = FSEventsGetCurrentEventId()
        idx.builtAt = Date().timeIntervalSince1970
        var starts: [(String, Int32)] = []
        for r in config.roots {
            let p = (expandTilde(r) as NSString).standardizingPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { continue }
            let id = Array(p.utf8).withUnsafeBufferPointer { idx.append(name: $0, parent: -1, flags: EntryFlag.dir | EntryFlag.root, mtime: 0) }
            idx.addDir(p, id)
            starts.append((p, id))
        }
        Walker(index: idx, rules: WalkRules(config)).run(starts)
        idx.generation += 1
        guard idx.healthy else { return nil }
        do { try idx.save(fingerprint: config.indexFingerprint) } catch { return nil }
        return idx
    }
}

// MARK: - Persistence

extension FileIndex {
    private static let magic: UInt64 = 0x53504F54_49445834 // "SPOTIDX4"

    /// Writes the pages to disk, then the small metadata file that makes them valid. Columns are
    /// edited in place while Spot runs, so the metadata only changes once everything is on disk.
    func save(fingerprint: String) throws {
        guard dir != nil, dirFD >= 0 else { return }
        for c in [low.flush, orig.flush, origOff.flush, origLen.flush, lowOff.flush, lowLen.flush, parent.flush, mtime.flush,
                  flags.flush, mask.flush, depth.flush, dirs.flush] { c() }
        guard healthy else { throw CocoaError(.fileWriteOutOfSpace) }
        var d = Data()
        func put<T>(_ v: T) { withUnsafeBytes(of: v) { d.append(contentsOf: $0) } }
        put(Self.magic)
        put(UInt64(count)); put(UInt64(low.count)); put(UInt64(orig.count)); put(lastEventId); put(builtAt); put(UInt64(deadCount))
        let fp = Array(fingerprint.utf8)
        put(UInt64(fp.count)); d.append(contentsOf: fp)
        // Through the folder handle, so a folder that has been renamed since (see `install`) is still the one written.
        let fd = openat(dirFD, "meta.tmp", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        let ok = d.withUnsafeBytes { write(fd, $0.baseAddress, d.count) == d.count } && fsync(fd) == 0
        guard ok, renameat(dirFD, "meta.tmp", dirFD, "meta") == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Opens the index saved in `dir`; nil when it is missing, from another version, or built for a different config.
    static func load(from dir: String, fingerprint: String) -> FileIndex? {
        guard let d = FileManager.default.contents(atPath: dir + "/meta") else { return nil }
        var o = 0
        func get<T>(_: T.Type) -> T? {
            guard o + MemoryLayout<T>.size <= d.count else { return nil }
            defer { o += MemoryLayout<T>.size }
            return d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: T.self) }
        }
        guard get(UInt64.self) == magic, let n = get(UInt64.self), let nl = get(UInt64.self), let no = get(UInt64.self), let ev = get(UInt64.self),
              let bt = get(Double.self), let dead = get(UInt64.self), let fl = get(UInt64.self),
              o + Int(fl) == d.count, d.subdata(in: o..<o + Int(fl)) == Data(fingerprint.utf8),
              n < UInt64(maxEntries), nl < UInt64(UInt32.max - 1), no < UInt64(UInt32.max - 1),
              let idx = FileIndex(dir: dir, counts: (Int(n), Int(nl), Int(no))) else { return nil }
        idx.lastEventId = ev; idx.builtAt = bt; idx.deadCount = Int(dead)
        idx.generation = 1
        return idx
    }

    /// Moves a finished index (built in a scratch folder) into place and keeps using it from there.
    func install(at live: String) throws {
        guard let cur = dir, cur != live else { return }
        let fm = FileManager.default
        let old = live + ".old"
        try? fm.removeItem(atPath: old)
        if fm.fileExists(atPath: live) { try fm.moveItem(atPath: live, toPath: old) }
        try fm.moveItem(atPath: cur, toPath: live)
        dir = live
        try? fm.removeItem(atPath: old)
    }
}
