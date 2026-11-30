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

    private func capture() -> CGImage? {
        // A fresh file per frame: CGImageSource decodes lazily, so reusing one path would
        // leave every earlier frame showing the last capture.
        let path = tmp + "/f\(frames.count)-\(UUID().uuidString).png"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-l\(panel.windowNumber)", path]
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
        step(after: 0.6) {}
        grab(0.8)
        for scene in scenes {
            step(after: 0) { [self] in keys.post("a", 0, .command); keys.post("\u{7f}", 51) } // ⌘A, ⌫
            for c in scene.query {
                step(after: 0.12) { [self] in keys.post(String(c), KeyTest.codes[c] ?? 0) }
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

    /// Every frame on one fixed canvas (the window grows as results appear), on a soft backdrop.
    private func writeGIF(to path: String) {
        let scale = 0.5
        let w = Int(Double(frames.map { $0.0.width }.max() ?? 0) * scale) + 40
        let h = Int(Double(frames.map { $0.0.height }.max() ?? 0) * scale) + 40
        guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.gif.identifier as CFString, frames.count, nil) else { return }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let space = CGColorSpaceCreateDeviceRGB()
        let gradient = CGGradient(colorsSpace: space, colors: [
            CGColor(red: 0.80, green: 0.86, blue: 0.95, alpha: 1), CGColor(red: 0.90, green: 0.85, blue: 0.94, alpha: 1)] as CFArray, locations: [0, 1])!
        for (img, delay) in frames {
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: w, y: h), options: [])
            ctx.interpolationQuality = .high
            let fw = Double(img.width) * scale, fh = Double(img.height) * scale
            // Top-aligned, horizontally centred (CoreGraphics' origin is bottom-left).
            ctx.draw(img, in: CGRect(x: (Double(w) - fw) / 2, y: Double(h) - 20 - fh, width: fw, height: fh))
            guard let frame = ctx.makeImage() else { continue }
            CGImageDestinationAddImage(dest, frame, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
        }
        CGImageDestinationFinalize(dest)
    }
}
