// Part of A7TETHER_SELFTEST=peaking: focus peaking (FocusPeaking.swift) against the fake camera.
// Needs a LUT folder (A7TETHER_LUTDIR) and the large drawn picture peak-test.jpg (dev/peaking-test --write) in today's folder.
// Snapshots: <A7TETHER_SNAPSHOT>-live.png (live view with peaking), -100.png (the large picture at 100 %, the part in view),
// and -live-window.png / -100-window.png (the real window).
import SwiftUI
import AppKit
import ImageIO

enum PeakingSelfTest {
    static func run(_ cam: Camera, check: (Bool, String) -> Void, wait: (Double, () -> Bool) -> Bool, picture: (String) -> Void) {
        func onMain<T>(_ f: () -> T) -> T { DispatchQueue.main.sync(execute: f) }
        let p = Peaking.shared
        let root = env["A7TETHER_ROOT"] ?? "/"
        func layer() -> PeakLayer? { Zoom.shared.view?.peak }
        func files() -> Int { (FileManager.default.enumerator(atPath: root)?.allObjects.count) ?? -1 }
        func save(_ cg: CGImage?, _ suffix: String) {
            guard let path = env["A7TETHER_SNAPSHOT"]?.replacingOccurrences(of: ".png", with: suffix) else { return }
            let ok = cg.flatMap { (try? NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))) } != nil
            check(ok, "peaking: picture saved to \(path)")
            picture(path.replacingOccurrences(of: ".png", with: "-window.png"))
        }
        /// Live pictures counted (decoded) and put on screen in `seconds`.
        func rate(_ seconds: Double) -> (shown: Double, onScreen: Double, made: Double, skipped: Int) {
            let a = onMain { (cam.framesShown, layer()?.frames ?? 0, layer()?.made ?? 0, layer()?.skipped ?? 0) }
            usleep(UInt32(seconds * 1_000_000))
            let b = onMain { (cam.framesShown, layer()?.frames ?? 0, layer()?.made ?? 0, layer()?.skipped ?? 0) }
            return (Double(b.0 - a.0) / seconds, Double(b.1 - a.1) / seconds, Double(b.2 - a.2) / seconds, b.3 - a.3)
        }

        check(wait(20) { cam.frame != nil && Zoom.shared.view != nil && Zoom.shared.file == nil && layer() != nil }, "peaking: live view with a peaking layer")
        check(onMain { !p.on && p.color == .red && p.level == .medium }, "peaking: off, Rød, Mellem by default")
        check(onMain { layer()?.layer.isHidden == true }, "peaking: hidden while off")
        let before = files()

        // Frame rate with peaking off and on.
        usleep(1_000_000)
        let off = rate(5)
        onMain { p.toggle() }  // what P does
        check(wait(10) { p.on && layer()?.last != nil && layer()?.layer.isHidden == false }, "peaking: P turns it on over live view")
        check(onMain { prefs.bool(forKey: "peakingOn") }, "peaking: on is remembered")
        usleep(1_000_000)
        let on = rate(5)
        let text = String(format: "off %.1f fps (%.1f on screen), on %.1f fps (%.1f on screen, %.1f peaking pictures/s, %d left out)",
                          off.shown, off.onScreen, on.shown, on.onScreen, on.made, on.skipped)
        print("SELFTEST INFO peaking fps: " + text)
        check(on.shown >= off.shown * 0.9 && on.onScreen >= off.onScreen * 0.9, "peaking: live view keeps its frame rate (\(text))")
        check(onMain { (layer()?.last?.width ?? 0) == Int(cam.frame?.size.width ?? -1) }, "peaking: live view measured at its own size")
        check(onMain {
            guard let l = layer(), let shown = l.layer.superlayer?.contents else { return false }
            return (shown as AnyObject) === l.source
        }, "peaking: measured on the picture as shown")
        usleep(500_000)
        onMain { save(layer()?.composite(), "-live.png") }

        // Colour and sensitivity, remembered.
        let made = onMain { layer()?.made ?? 0 }
        onMain { p.color = .yellow; p.level = .high }
        check(onMain { prefs.string(forKey: "peakingColor") == "Gul" && prefs.string(forKey: "peakingLevel") == "Høj" }, "peaking: colour and sensitivity remembered")
        check(wait(5) {
            guard let l = layer(), l.made > made + 1, let r = l.last, let k = r.marked.firstIndex(of: true),
                  let px = r.image.dataProvider?.data as Data? else { return false }
            return px[4 * k] == 255 && px[4 * k + 1] == 230 && px[4 * k + 2] == 0
        }, "peaking: overlay turns yellow")
        onMain { p.color = .red; p.level = .medium }

        // Together with the ghost overlay, the turned live view and a look.
        onMain { Ghost.shared.on = true }
        check(wait(10) { GhostLayer.current?.fitted != nil && GhostLayer.current?.layer.isHidden == false && layer()?.layer.isHidden == false },
              "peaking: shown together with the ghost overlay")
        check(onMain { (layer()?.layer.zPosition ?? 0) > (GhostLayer.current?.layer.zPosition ?? 0) }, "peaking: above the ghost overlay")
        onMain { Ghost.shared.on = false }
        onMain { prefs.set(90, forKey: "rotation") }
        check(wait(10) {
            guard let f = cam.frame, let r = layer()?.last else { return false }
            return r.width == Int(f.size.height) && r.height == Int(f.size.width)
        }, "peaking: turns with live view")
        onMain { prefs.set(0, forKey: "rotation") }
        let looks = Looks.shared
        check(wait(15) { !looks.all.isEmpty }, "peaking: looks loaded (\(onMain { looks.all.count }))")
        onMain { looks.current = looks.all.first }
        usleep(500_000)
        check(onMain {
            guard let l = layer(), let shown = l.layer.superlayer?.contents else { return false }
            return looks.current != nil && (shown as AnyObject) === l.source && !l.layer.isHidden
        }, "peaking: on the picture with look (\(onMain { looks.current?.name ?? "-" }))")
        onMain { looks.current = nil }
        check(files() == before, "peaking: no files written by live view (\(before) -> \(files()))")

        // The large drawn picture at 100 %: sharp half, blurred half, noisy flat part (dev/peaking-test.swift).
        check(wait(20) { cam.shots.contains { $0.display.lastPathComponent == "peak-test.jpg" } }, "peaking: drawn test picture there")
        guard let shot = onMain({ cam.shots.first { $0.display.lastPathComponent == "peak-test.jpg" } }) else { return }
        onMain { cam.show(shot) }
        check(wait(10) { cam.shownPhoto != nil && Zoom.shared.file == shot.display }, "peaking: large picture shown")
        check(wait(10) { (layer()?.last?.width ?? 0) > 0 && layer()?.source != nil && layer()?.layer.isHidden == false }, "peaking: on the large picture (fit, \(onMain { layer()?.last?.width ?? 0 }) px)")
        let fitWidth = onMain { layer()?.last?.width ?? 0 }
        onMain { Zoom.shared.toggle() }
        check(wait(15) { Zoom.shared.percent == 100 && Zoom.shared.view?.fullLoaded == true }, "peaking: 100 % (\(onMain { Zoom.shared.percent }) %)")
        check(wait(15) { layer()?.last?.width == 6000 && layer()?.layer.isHidden == false }, "peaking: measured on every pixel at 100 % (\(onMain { layer()?.last?.width ?? 0 }) px, fit \(fitWidth) px)")
        if let r = onMain({ layer()?.last }), r.width == 6000 {
            let w = r.width, h = r.height, top = h * 2 / 3, m = w / 60
            func share(_ xs: Range<Int>, _ ys: Range<Int>) -> Double {
                var n = 0, all = 0
                for y in stride(from: ys.lowerBound, to: ys.upperBound, by: 2) { for x in stride(from: xs.lowerBound, to: xs.upperBound, by: 2) { all += 1; if r.marked[y * w + x] { n += 1 } } }
                return Double(n) / Double(max(all, 1))
            }
            let sharp = share(m..<(w / 2 - m), m..<(top - m)), soft = share((w / 2 + m)..<(w - m), m..<(top - m)), flat = share(m..<(w - m), (top + m)..<(h - m))
            check(sharp > 4 * soft && sharp > 0.01 && flat < 0.002,
                  String(format: "peaking: 100 %% sharp %.2f %%, blurred %.2f %%, noisy flat %.3f %%", sharp * 100, soft * 100, flat * 100))
        }
        // Panning does not measure again.
        let count = onMain { layer()?.made ?? 0 }
        onMain {
            guard let v = Zoom.shared.view else { return }
            var b = v.contentView.bounds
            b.origin.x -= b.width / 3
            v.contentView.scroll(to: v.contentView.constrainBoundsRect(b).origin)
            v.reflectScrolledClipView(v.contentView)
        }
        usleep(1_200_000)
        check(onMain { layer()?.made ?? 0 } == count, "peaking: panning keeps the overlay (\(count) -> \(onMain { layer()?.made ?? 0 }))")
        onMain { save(layer()?.composite(part: Zoom.shared.view?.visiblePart() ?? CGRect(x: 0, y: 0, width: 1, height: 1)), "-100.png") }

        // Never in a copy with look, never in the client window.
        onMain { looks.current = looks.all.first }
        func saveCopy() -> URL? {
            let old = onMain { looks.saved }
            onMain { looks.save(shot.display) }
            _ = wait(30) { looks.saved != nil && looks.saved != old }
            return onMain { looks.saved != old ? looks.saved : nil }
        }
        func pixels(_ url: URL?) -> Data? {
            guard let url, let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
                  let ctx = CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 2400,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 600, height: 400))
            return ctx.data.map { Data(bytes: $0, count: 2400 * 400) }
        }
        let withPeaking = saveCopy()
        onMain { p.on = false }
        let without = saveCopy()
        onMain { p.on = true }
        let a = pixels(withPeaking), b = pixels(without)
        check(a != nil && a == b, "peaking: not in the copy with look (\(withPeaking?.lastPathComponent ?? "-") = \(without?.lastPathComponent ?? "-"))")
        onMain { looks.current = nil }
        let client = ClientDisplay.shared
        onMain { client.open() }
        check(wait(5) { client.window?.isVisible == true }, "peaking: client window open")
        usleep(800_000)
        func names(_ l: CALayer?) -> [String] { guard let l else { return [] }; return [l.name ?? ""] + (l.sublayers ?? []).flatMap(names) }
        check(onMain { !names(client.window?.contentView?.layer).contains("peaking") && layer()?.layer.isHidden == false },
              "peaking: not in the client window, still on in the main window")
        onMain { client.close() }

        onMain { p.toggle() }
        check(wait(5) { !p.on && layer()?.layer.isHidden == true && !prefs.bool(forKey: "peakingOn") }, "peaking: P turns it off")
        onMain { Zoom.shared.toggle(); cam.backToLive() }
    }
}
