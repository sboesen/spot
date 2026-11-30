import Foundation

/// Headless mode for testing ranking and speed: `Spot --query cale`, `Spot --bench`, `Spot --rebuild`.
enum CLI {
    static func run(_ args: [String]) -> Never {
        let engine = Engine(config: Config.load())
        if args.contains("--rebuild") {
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
