import Foundation

/// Match quality of a query against a name, on a fixed scale:
///   1000 exact, 980 exact minus extension, ~860-900 prefix,
///   ~740-780 substring at a word start, ~580-620 substring elsewhere,
///   <= 560 fuzzy (letters in order), -1 no match.
/// Callers add their own bonuses on top (app, recency, learned picks).
enum Matcher {
    @inline(__always) static func isSep(_ c: UInt8) -> Bool {
        switch c {
        case 32, 45, 95, 46, 47, 40, 41, 91, 93, 44, 38, 43, 58, 64, 35, 39: return true
        default: return false
        }
    }
    @inline(__always) static func isDigit(_ c: UInt8) -> Bool { c >= 48 && c <= 57 }
    @inline(__always) static func isAlpha(_ c: UInt8) -> Bool { (c | 0x20) >= 97 && (c | 0x20) <= 122 }

    /// Whether position i starts a word: after a separator, a camelCase hump, or a letter/digit switch.
    @inline(__always)
    static func boundary(_ t: UnsafePointer<UInt8>, _ o: UnsafePointer<UInt8>?, _ i: Int) -> Bool {
        if i == 0 { return true }
        let p = t[i - 1], c = t[i]
        if isSep(p) { return true }
        if let o = o {
            let op = o[i - 1], oc = o[i]
            if op >= 97 && op <= 122 && oc >= 65 && oc <= 90 { return true }
        }
        if isDigit(p) != isDigit(c) && (isAlpha(p) || isAlpha(c)) { return true }
        return false
    }

    /// Cheap reject: are q's bytes a subsequence of t?
    @inline(__always)
    static func isSubsequence(_ q: UnsafeBufferPointer<UInt8>, _ t: UnsafePointer<UInt8>, _ n: Int) -> Bool {
        let m = q.count
        if m > n { return false }
        var j = 0, i = 0
        while i < n {
            if t[i] == q[j] { j += 1; if j == m { return true } }
            i += 1
        }
        return false
    }

    /// - Parameters:
    ///   - t: folded (lowercase) name bytes
    ///   - o: original-case bytes when they line up with t (for camelCase), else nil
    static func score(_ q: UnsafeBufferPointer<UInt8>, _ t: UnsafePointer<UInt8>, _ n: Int,
                      _ o: UnsafePointer<UInt8>?) -> Int32 {
        let m = q.count
        if m == 0 { return 500 }
        if m > n { return -1 }
        let q0 = q[0]
        let qb = q.baseAddress!
        // Length of the name without its extension.
        var stem = n
        var k = n - 1
        while k > 0 { if t[k] == 46 { stem = k; break }; k -= 1 }
        let extra = min(n - m, 40)

        var best: Int32 = -1
        var i = 0
        while i <= n - m {
            if t[i] == q0 && memcmp(t + i, qb, m) == 0 {
                if i == 0 {
                    if m == n { return 1000 }
                    if m == stem { return 980 }
                    return Int32(900 - extra)
                }
                if boundary(t, o, i) {
                    let s = Int32(780 - min(i, 20) - extra / 2)
                    return max(best, s)
                }
                if best < 0 { best = Int32(620 - min(i, 20) - extra / 2) }
            }
            i += 1
        }
        if best >= 0 { return best }
        return fuzzy(q, t, n, o, extra: extra)
    }

    /// Two alignments (earliest letters, and word starts first); keeps the better one.
    static func fuzzy(_ q: UnsafeBufferPointer<UInt8>, _ t: UnsafePointer<UInt8>, _ n: Int,
                      _ o: UnsafePointer<UInt8>?, extra: Int) -> Int32 {
        let m = q.count
        guard m <= 64 else { return -1 }
        return withUnsafeTemporaryAllocation(of: Int.self, capacity: 2 * m) { buf -> Int32 in
        let a = UnsafeMutableBufferPointer(rebasing: buf[0..<m])
        let b = UnsafeMutableBufferPointer(rebasing: buf[m..<2 * m])
        // Greedy earliest.
        var j = 0
        for i in 0..<n where j < m && t[i] == q[j] { a[j] = i; j += 1 }
        if j < m { return -1 }
        // Prefer word starts when the rest still fits.
        var pos = 0
        for qi in 0..<m {
            var pick = -1, first = -1
            var i = pos
            while i < n {
                if t[i] == q[qi] {
                    if first < 0 { first = i }
                    if boundary(t, o, i) && fits(q, qi + 1, t, n, from: i + 1) { pick = i; break }
                }
                i += 1
            }
            if pick < 0 { pick = first }
            b[qi] = pick
            pos = pick + 1
        }
        return max(rate(UnsafeBufferPointer(a), t, n, o, extra: extra), rate(UnsafeBufferPointer(b), t, n, o, extra: extra))
        }
    }

    @inline(__always)
    static func fits(_ q: UnsafeBufferPointer<UInt8>, _ from: Int, _ t: UnsafePointer<UInt8>, _ n: Int, from start: Int) -> Bool {
        var j = from
        if j >= q.count { return true }
        var i = start
        while i < n { if t[i] == q[j] { j += 1; if j == q.count { return true } }; i += 1 }
        return false
    }

    static func rate(_ p: UnsafeBufferPointer<Int>, _ t: UnsafePointer<UInt8>, _ n: Int, _ o: UnsafePointer<UInt8>?, extra: Int) -> Int32 {
        var s = 380
        var prev = -2
        var bounds = 0
        var looseRuns = 0
        for (k, i) in p.enumerated() {
            let b = boundary(t, o, i)
            if b { s += 26; bounds += 1 }
            if i == prev + 1 { s += 18 }
            else {
                // A run of letters that starts mid-word is a weak signal; two of them is noise
                // (that is what makes "cale" match "cache_table.e" in other launchers).
                if !b { looseRuns += 1; if looseRuns > 1 { return -1 } }
                if k > 0 { s -= min((i - prev - 1) * 4, 40) }
            }
            prev = i
        }
        // Letters spread across a long name (hashes, UUIDs) are coincidence, not intent.
        if p[p.count - 1] - p[0] + 1 > max(p.count * 6, 24) { return -1 }
        if bounds == p.count && p.count >= 2 { s += 40 } // pure initials, e.g. "vsc" -> Visual Studio Code
        s -= min(p[0] * 3, 36)
        s -= extra / 4
        return Int32(min(s, 560))
    }

    /// Typo-tolerant match: the query appears somewhere in the name with at most 1 edit
    /// (5–7 letters) or 2 edits (8+): a wrong, missing, extra or swapped letter.
    /// Always scores below exact and in-order fuzzy matches.
    static func typo(_ q: UnsafeBufferPointer<UInt8>, _ t: UnsafePointer<UInt8>, _ n: Int) -> Int32 {
        let m = q.count
        let maxD: Int32 = m >= 8 ? 2 : m >= 5 ? 1 : 0
        if maxD == 0 || n + Int(maxD) < m || m > 64 || n == 0 { return -1 }
        let w = n + 1
        return withUnsafeTemporaryAllocation(of: Int32.self, capacity: 3 * w) { buf -> Int32 in
            var p2 = 0, p1 = w, c = 2 * w
            for j in 0...n { buf[p1 + j] = 0 } // row 0: the match may start anywhere
            for i in 1...m {
                buf[c] = Int32(i)
                var rowMin = buf[c]
                let qi = q[i - 1]
                for j in 1...n {
                    var v = buf[p1 + j - 1] + (qi == t[j - 1] ? 0 : 1)
                    v = min(v, buf[p1 + j] + 1, buf[c + j - 1] + 1)
                    if i > 1 && j > 1 && qi == t[j - 2] && q[i - 2] == t[j - 1] { v = min(v, buf[p2 + j - 2] + 1) }
                    buf[c + j] = v
                    if v < rowMin { rowMin = v }
                }
                if rowMin > maxD { return -1 }
                (p2, p1, c) = (p1, c, p2)
            }
            var best = Int32.max, end = 0
            for j in 0...n where buf[p1 + j] < best { best = buf[p1 + j]; end = j }
            if best > maxD { return -1 }
            let start = max(0, end - m)
            var s = 500 - 70 * Int(best)
            if start <= Int(best) { s += 40 } else if boundary(t, nil, start) { s += 20 }
            s -= min(n - m, 40) / 4
            return Int32(min(s, 520))
        }
    }

    /// Normal score, falling back to typo tolerance.
    static func rank(_ q: UnsafeBufferPointer<UInt8>, _ t: UnsafePointer<UInt8>, _ n: Int, _ o: UnsafePointer<UInt8>?) -> Int32 {
        let s = isSubsequence(q, t, n) ? score(q, t, n, o) : -1
        return s >= 0 ? s : typo(q, t, n)
    }

    static func rank(_ q: [UInt8], _ t: [UInt8], orig: [UInt8]? = nil) -> Int32 {
        guard !t.isEmpty else { return -1 }
        return q.withUnsafeBufferPointer { qb in
            t.withUnsafeBufferPointer { tb in
                if let o = orig, o.count == t.count {
                    return o.withUnsafeBufferPointer { ob in rank(qb, tb.baseAddress!, tb.count, ob.baseAddress) }
                }
                return rank(qb, tb.baseAddress!, tb.count, nil)
            }
        }
    }

    /// Positions in `title` to highlight for `query` (case-insensitive), for display only.
    static func highlight(_ query: String, in title: String) -> [NSRange] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        let ns = title as NSString
        let r = ns.range(of: q, options: [.caseInsensitive, .diacriticInsensitive])
        if r.location != NSNotFound { return [r] }
        // Fuzzy: mark letters greedily, preferring word starts.
        let tq = Array(q.lowercased().utf16), tt = Array(title.lowercased().utf16)
        guard tt.count == ns.length else { return [] }
        var out: [NSRange] = []
        var j = 0, i = 0
        while i < tt.count && j < tq.count {
            if tt[i] == tq[j] { out.append(NSRange(location: i, length: 1)); j += 1 }
            i += 1
        }
        return j == tq.count ? out : []
    }
}

/// A query lowered and folded the same way names are.
struct Token {
    let bytes: [UInt8]
    let mask: UInt32

    init(_ s: String) {
        let b: [UInt8]
        if s.utf8.allSatisfy({ $0 < 0x80 }) { b = s.utf8.map(lowerASCII) } else { b = foldUnicode(s) }
        bytes = b
        mask = b.reduce(0) { $0 | charBit($1) }
    }
}
