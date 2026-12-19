// Part of A7TETHER_SELFTEST=client: the client window (ClientWindow.swift) against the fake camera.
// Screens are simulated (ClientDisplay.testScreens), and full screen is only simulated, so the test never takes over the Mac.
// Snapshots: <A7TETHER_SNAPSHOT>-billede.png and -live.png (rendered), -billede-vindue.png (the real window).
import SwiftUI
import AppKit

enum ClientSelfTest {
    static func run(_ cam: Camera, check: (Bool, String) -> Void, wait: (Double, () -> Bool) -> Bool) {
        func onMain<T>(_ f: () -> T) -> T { DispatchQueue.main.sync(execute: f) }
        let c = ClientDisplay.shared
        func framesIn(_ seconds: Double) -> Int {
            let n = onMain { cam.framesShown }
            usleep(UInt32(seconds * 1_000_000))
            return onMain { cam.framesShown } - n
        }
        let alone = framesIn(3)

        // Open and close.
        onMain { prefs.set(false, forKey: "showLatest"); c.source = .picture; c.showLook = true; c.open() }
        check(wait(5) { c.isOpen && c.window?.isVisible == true }, "client window opens")
        check(onMain { c.window?.backgroundColor == .black && c.window?.standardWindowButton(.closeButton)?.isHidden == true
                       && c.window?.titleVisibility == .hidden }, "client window: black, no buttons, no title")
        check(onMain { NSApp.windows.filter(\.isVisible).count >= 2 }, "main window stays open beside it")
        let real = onMain { c.screens }
        onMain { c.testScreens = Array(real.prefix(1)); c.screensChanged() }
        check(onMain { c.screens.count == 1 && !c.isFullScreen && c.window?.styleMask.contains(.resizable) == true },
              "one screen: a normal resizable window, no screen choice")

        // Picture (default): the newest picture, with a fade to the next one.
        check(wait(15) { !c.showsLive && c.picture != nil }, "source picture: newest picture shown")
        let token = onMain { c.pictureToken }, before = onMain { cam.shots.count }
        onMain { cam.trigger(timer: 0) }
        check(wait(25) { cam.shots.count > before && c.pictureToken > token && c.picture != nil },
              "new picture replaces the old one with a fade (token \(token) -> \(onMain { c.pictureToken }))")

        // Look on pictures, and the original as an option.
        let looks = Looks.shared
        check(wait(15) { !looks.all.isEmpty }, "looks loaded (\(onMain { looks.all.count }))")
        onMain { looks.current = looks.all.first }
        check(wait(5) { c.lookOn && differs(c.picture, c.original) }, "active look shown on the picture (\(onMain { looks.current?.name ?? "-" }))")
        onMain { c.showLook = false }
        check(wait(5) { !c.lookOn && !differs(c.picture, c.original) }, "option off: the original without look")
        onMain { c.showLook = true }
        check(wait(5) { c.lookOn }, "look back on")
        snapshot(c, "-billede")

        // Live view: the main window's frames, not decoded again, and the main window keeps its speed.
        onMain { c.source = .live }
        check(wait(3) { c.showsLive }, "source live view")
        let together = framesIn(3)
        check(together * 10 >= alone * 8, "live view speed with the client window: \(together) frames in 3 s, \(alone) without")
        snapshot(c, "-live")

        // Følg hovedvinduet.
        onMain { cam.backToLive(); c.source = .follow }
        check(wait(3) { c.showsLive }, "follow: main window in live view -> live view")
        onMain { prefs.set(true, forKey: "showLatest") }
        check(wait(10) { !c.showsLive && c.picture != nil && cam.latestPhoto != nil }, "follow: main window on newest picture -> picture")
        if let older = onMain({ cam.shots.last }) {
            onMain { cam.show(older) }
            check(wait(10) { cam.shownPhoto != nil && c.original?.width == cam.shownPhoto?.cgImage(forProposedRect: nil, context: nil, hints: nil)?.width
                             && c.pictureToken > 0 }, "follow: a picture opened in the main window is shown (same decoded picture)")
        }
        onMain { cam.backToLive(); prefs.set(false, forKey: "showLatest"); c.source = .picture }

        // Screens: an AirPlay display comes, the window goes full screen on it, the display goes away.
        let tv = ClientScreen(id: 4242, name: "Stue-tv")
        onMain { c.testScreens = Array(real.prefix(1)) + [tv]; c.screensChanged() }
        check(onMain { c.screens.contains(tv) }, "new screen listed: \(onMain { c.screens.map(\.name).joined(separator: ", ") })")
        onMain { c.show(on: tv.id) }
        check(wait(3) { c.chosen == tv.id && c.isFullScreen }, "Vis på Stue-tv: full screen there")
        onMain { c.testScreens = Array(real.prefix(1)); c.screensChanged() }
        check(wait(3) { c.chosen == nil && !c.isFullScreen && c.window?.isVisible == true && c.window?.screen == NSScreen.main },
              "screen gone: window back on the main screen as a normal window")
        onMain { c.testScreens = Array(real.prefix(1)) + [tv]; c.screensChanged(); c.show(on: tv.id) }
        check(wait(3) { c.isFullScreen }, "full screen again")
        onMain { c.window?.cancelOperation(nil) }
        check(wait(3) { !c.isFullScreen && c.chosen == nil && c.window?.isVisible == true }, "Esc leaves full screen")
        onMain { c.show(on: 999) }
        check(onMain { c.chosen == nil && !c.isFullScreen }, "an unknown screen is ignored")

        // The cursor hides after 2 s without movement over the window, and comes back when the mouse moves.
        let cursor: [Bool] = onMain {
            guard let f = c.window?.frame else { return [false, false, false] }
            let mid = NSPoint(x: f.midX, y: f.midY), t = Date()
            c.checkCursor(now: t, mouse: mid)
            c.checkCursor(now: t.addingTimeInterval(1), mouse: mid)
            let after1 = c.cursorHidden
            c.checkCursor(now: t.addingTimeInterval(2.5), mouse: mid)
            let after2 = c.cursorHidden
            c.checkCursor(now: t.addingTimeInterval(3), mouse: NSPoint(x: mid.x + 10, y: mid.y))
            return [!after1, after2, !c.cursorHidden]
        }
        check(cursor == [true, true, true], "cursor: shown after 1 s, hidden after 2 s, back on movement \(cursor)")

        // Close, open again, close.
        onMain { c.close() }
        check(wait(3) { !c.isOpen && c.window == nil }, "client window closes")
        check(onMain { NSApp.windows.contains { $0.isVisible && $0.title == appName } }, "main window still open")
        onMain { c.toggle() }
        check(wait(3) { c.isOpen && c.window?.isVisible == true && c.source == .picture }, "opens again with the same choices")
        onMain { c.toggle() }
        check(wait(3) { !c.isOpen }, "closes again")
        onMain { c.testScreens = nil; c.screensChanged() }
    }

    /// The two pictures look different (a look is on).
    static func differs(_ a: NSImage?, _ b: CGImage?) -> Bool {
        guard let a = a?.cgImage(forProposedRect: nil, context: nil, hints: nil), let b else { return false }
        func pixels(_ i: CGImage) -> [UInt8] {
            var d = [UInt8](repeating: 0, count: 16 * 16 * 4)
            d.withUnsafeMutableBytes { p in
                CGContext(data: p.baseAddress, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?
                    .draw(i, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            }
            return d
        }
        return zip(pixels(a), pixels(b)).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) } > 16 * 16 * 3
    }

    /// The window's content rendered at TV size, and the real window as it is on screen.
    static func snapshot(_ c: ClientDisplay, _ suffix: String) {
        guard let path = env["A7TETHER_SNAPSHOT"] else { return }
        usleep(1_000_000)  // let the fade finish
        DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                let r = ImageRenderer(content: ClientView(model: c).frame(width: 1280, height: 720))
                r.scale = 1
                if let tiff = r.nsImage?.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "\(suffix).png")))
                }
            }
            if let v = c.window?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "\(suffix)-vindue.png")))
            }
        }
    }
}
