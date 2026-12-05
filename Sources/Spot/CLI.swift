import Foundation

/// Headless mode for testing ranking and speed: `Spot --query cale`, `Spot --bench`, `Spot --rebuild`.
enum CLI {
    static func run(_ args: [String]) -> Never {
        let engine = Engine(config: Config.load())
        if args.contains("--rebuild") {
            guard engine.ownsIndex else { print("Spot is running and owns the index; quit it first (or set SPOT_INDEX_DIR)."); exit(1) }
            try? FileManager.default.removeItem(atPath: Engine.snapshotPath)
            let t0 = CFAbsoluteTimeGetCurrent()
            engine.queue.sync { engine.loadApps(); engine.rebuild(blocking: true) }
            print(String(format: "rebuilt in %.2f s — %@", CFAbsoluteTimeGetCurrent() - t0, engine.status))
        } else {
            engine.start(log: true)
        }
        if let i = args.firstIndex(of: "--query"), i + 1 < args.count {
            let q = args[(i + 1)...].joined(separator: " ")
            let t0 = CFAbsoluteTimeGetCurrent()
            let r = engine.queue.sync { engine.search(q) }
            print(String(format: "%@  (%.2f ms)", q, (CFAbsoluteTimeGetCurrent() - t0) * 1000))
            for it in r { print(String(format: "  %5d  %-8@ %@   %@", it.score, "\(it.kind)", it.title, it.subtitle)) }
        }
        if args.contains("--watch-test") {
            // Creates, renames and deletes a file and checks that search follows within a second.
            let dir = FileManager.default.currentDirectoryPath
            let name = "spotwatch-\(Int.random(in: 100000...999999))"
            func find(_ q: String) -> Bool { engine.queue.sync { engine.search(q, limit: 20) }.contains { $0.title.hasPrefix(q) } }
            Thread.sleep(forTimeInterval: 1.5) // let the replay of old events finish
            FileManager.default.createFile(atPath: "\(dir)/\(name).txt", contents: Data())
            Thread.sleep(forTimeInterval: 1.2)
            print("created  → found:", find(name))
            try? FileManager.default.moveItem(atPath: "\(dir)/\(name).txt", toPath: "\(dir)/\(name)-renamed.txt")
            Thread.sleep(forTimeInterval: 1.2)
            print("renamed  → new found:", find(name + "-renamed"), " old gone:", !engine.queue.sync { engine.search(name, limit: 20) }.contains { $0.title == name + ".txt" })
            try? FileManager.default.createDirectory(atPath: "\(dir)/\(name)-dir/sub", withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: "\(dir)/\(name)-dir/sub/deep.md", contents: Data())
            Thread.sleep(forTimeInterval: 1.2)
            print("new tree → deep file found:", engine.queue.sync { engine.search("\(name) deep", limit: 20) }.contains { $0.title == "deep.md" })
            try? FileManager.default.removeItem(atPath: "\(dir)/\(name)-renamed.txt")
            try? FileManager.default.removeItem(atPath: "\(dir)/\(name)-dir")
            Thread.sleep(forTimeInterval: 1.2)
            print("deleted  → gone:", !find(name))
        }
        if args.contains("--bench-median") {
            // Each query typed one letter at a time, 15 rounds; reports the median time of every keystroke.
            let queries = ["c", "ca", "cal", "cale", "calendar", "saf", "term", "pref", "wifi", "dark mode", "readme",
                           "read me", "pdf", "downloads", "calnedar", "screenshto", "a", "e", "st", "zzzqqq", "tmp spot", "my doc"]
            _ = engine.queue.sync { engine.search("warmup") }
            var out: [String] = []
            for q in queries {
                var per: [[Double]] = []
                for _ in 0..<15 {
                    var times: [Double] = []
                    var prefix = ""
                    _ = engine.queue.sync { engine.search("zzqx9") }   // drop any narrowing state
                    for ch in q {
                        prefix.append(ch)
                        let t0 = CFAbsoluteTimeGetCurrent()
                        _ = engine.queue.sync { engine.search(prefix) }
                        times.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                    }
                    per.append(times)
                }
                let meds = (0..<q.count).map { k -> Double in let v = per.map { $0[k] }.sorted(); return v[v.count / 2] }
                out.append(String(format: "%-10@ %@", q, meds.map { String(format: "%5.2f", $0) }.joined(separator: " ")))
            }
            print(out.joined(separator: "\n"))
        }
        if args.contains("--verify-cache") {
            // Narrowed searches (typed letter by letter) must find what a cold scan of the whole index finds.
            // Which of several exactly-tied hits survive the top-K cut depends on how the scan is sliced, so
            // every hit scoring above the cut-off must match and the scores must be identical.
            let qs = ["c","ca","cal","cale","calendar","saf","term","read me","readme","pdf","a","e","st","tmp spot","my doc","notes","index","main swift","config","photos","doc","xcode","zip","report","invoice","2024","img","mp4","the","ing","s","sp","spo","spot","un","und","tmp","t","tm"]
            func hits(_ text: String) -> [Hit] {
                let parts = text.split(separator: " ").map { Token(String($0)) }
                return engine.queue.sync { engine.searchFiles(others: parts.dropLast().map(\.bytes), last: parts.last!, limit: 60) }
            }
            var bad = 0
            for q in qs {
                _ = hits("zzqx9")
                var typed: [Hit] = []
                var prefix = ""
                for ch in q { prefix.append(ch); typed = hits(prefix) }
                _ = hits("zzqx9")
                let cold = hits(q)
                let floor = cold.map(\.score).min() ?? 0
                let above = { (h: [Hit]) in h.filter { $0.score > floor }.map { "\($0.id):\($0.score)" } }
                if typed.map(\.score) != cold.map(\.score) || above(typed) != above(cold) { bad += 1; print("MISMATCH for '\(q)'") }
            }
            print("verify-cache: \(qs.count) queries, \(bad) mismatches")
        }
        if args.contains("--bench") {
            let queries = ["c", "ca", "cal", "cale", "calendar", "saf", "term", "pref", "wifi", "dark mode", "readme",
                           "read me", "pdf", "downloads", "calnedar", "screenshto", "a", "zzzqqq"]
            _ = engine.queue.sync { engine.search("warmup") }
            for q in queries {
                // Typed one letter at a time, like a real user, so incremental narrowing is exercised.
                var times: [Double] = []
                var prefix = ""
                for ch in q {
                    prefix.append(ch)
                    let t0 = CFAbsoluteTimeGetCurrent()
                    _ = engine.queue.sync { engine.search(prefix) }
                    times.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                }
                let top = engine.queue.sync { engine.search(q) }.first.map { "\($0.title)  [\($0.kind)]" } ?? "—"
                print(String(format: "%-12@ max %6.2f ms  last %6.2f ms   → %@", q, times.max()!, times.last!, top))
            }
        }
        exit(0)
    }
}
