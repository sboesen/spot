import AppKit
import ImageIO
import UniformTypeIdentifiers

/// `SPOT_DEMO_DIR=… Spot --record-demo <out dir>`: types a few queries with real key events,
/// captures the window after every keystroke and writes `demo.gif` plus a still per scene.
final class DemoRecorder {
    struct Scene { let query: String; let still: String? }
    let scenes = [
        Scene(query: "cale", still: "cale"),
        Scene(query: "pref", still: nil),
        Scene(query: "dark mode", still: nil),
        Scene(query: "calnedar", still: nil),
        Scene(query: "proj read", still: nil),
        Scene(query: "taxes", still: nil),
        Scene(query: "12*4.5+3", still: nil),
    ]
    let launcher: Launcher
    let out: String
    let keys: KeyTest
    var frames: [(CGImage, Double)] = []
    let tmp: String

    init(launcher: Launcher, out: String) {
        self.launcher = launcher
        self.out = out
        keys = KeyTest(launcher: launcher)
        tmp = NSTemporaryDirectory() + "spot-demo-frames"
        try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
    }

    private var panel: NSWindow { NSApp.windows.first { $0 is LauncherPanel }! }

    /// Plain window behind the launcher. Glass renders against whatever is behind it, and a
    /// window-only capture has nothing behind it (it comes out as a grey square); capturing this
    /// screen region instead shows the real look, and nothing else from the desktop.
    static let backdropColor = NSColor(calibratedRed: 0.96, green: 0.96, blue: 0.97, alpha: 1)
    private var backdrop: NSWindow?
    private var region = CGRect.zero   // top-left screen coordinates, for screencapture -R

    private func placeBackdrop() {
        let f = panel.frame
        let screen = panel.screen ?? NSScreen.main!
        let maxH = Launcher.barHeight + CGFloat(Launcher.maxRows) * Launcher.rowHeight + 12
        let margin: CGFloat = 36
        let rect = NSRect(x: f.minX - margin, y: f.maxY + margin - maxH - 2 * margin, width: f.width + 2 * margin, height: maxH + 2 * margin)
        let w = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        w.backgroundColor = Self.backdropColor
        w.level = NSWindow.Level(rawValue: panel.level.rawValue - 1)
        w.ignoresMouseEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.orderFront(nil)
        backdrop = w
        region = CGRect(x: rect.minX, y: screen.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
    }

    private func capture() -> CGImage? {
        // A fresh file per frame: CGImageSource decodes lazily, so reusing one path would
        // leave every earlier frame showing the last capture.
        let path = tmp + "/f\(frames.count)-\(UUID().uuidString).png"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-R\(Int(region.minX)),\(Int(region.minY)),\(Int(region.width)),\(Int(region.height))", path]
        try? p.run(); p.waitUntilExit()
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    /// Steps run one after another through the normal event loop, so posted keys get delivered.
    private var steps: [(delay: Double, run: () -> Void)] = []
    private func step(after delay: Double, _ run: @escaping () -> Void) { steps.append((delay, run)) }
    private func grab(_ hold: Double, still: String? = nil) {
        step(after: 0) { [self] in
            guard let f = capture() else { return }
            frames.append((f, hold))
            if let name = still { write(png: f, to: out + "/\(name).png") }
        }
    }

    func run() {
        launcher.stayOpen = true
        launcher.onAction = { _, _ in }
        launcher.show()
        placeBackdrop()
        panel.orderFrontRegardless()
        step(after: 0.6) {}
        grab(0.8)
        for scene in scenes {
            // Text is set directly rather than posted as keys: a recording shouldn't depend on
            // keyboard focus (the key handling itself is covered by --keytest).
            step(after: 0) { [self] in launcher.setQuery("") }
            var typed = ""
            for c in scene.query {
                typed.append(c)
                let q = typed
                step(after: 0.12) { [self] in launcher.setQuery(q) }
                step(after: 0.12) {}
                grab(0.07)
            }
            step(after: 0.35) {}
            grab(1.7, still: scene.still)
        }
        step(after: 0) { [self] in
            writeGIF(to: out + "/demo.gif")
            print("wrote \(frames.count) frames to \(out)/demo.gif")
            exit(0)
        }
        next(0)
    }

    private func next(_ i: Int) {
        guard i < steps.count else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + steps[i].delay) { [self] in
            steps[i].run()
            next(i + 1)
        }
    }

    private func write(png: CGImage, to path: String) {
        guard let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(d, png, nil)
        CGImageDestinationFinalize(d)
    }

    /// Frames are already complete scenes (backdrop included); just scale them down.
    private func writeGIF(to path: String) {
        let scale = 0.5
        guard let first = frames.first?.0 else { return }
        let w = Int(Double(first.width) * scale), h = Int(Double(first.height) * scale)
        guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.gif.identifier as CFString, frames.count, nil) else { return }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let space = CGColorSpaceCreateDeviceRGB()
        for (img, delay) in frames {
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.interpolationQuality = .high
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let frame = ctx.makeImage() else { continue }
            CGImageDestinationAddImage(dest, frame, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
        }
        CGImageDestinationFinalize(dest)
    }
}
