import AppKit
import IOKit

/// Automatic reconnect: when the camera goes (cable pulled, switched off, asleep, helper gone), Camera asks here
/// how long to wait, what to say and whether a look for the camera should be a cheap one. Polls every 2 s, after
/// a minute every 5 s, and at once when the Mac wakes. No dialogs, no sounds.
/// Thread safe: Camera calls it from its own queue and from the main thread.
final class Reconnect {
    static let shared = Reconnect()
    static let lostText = "Forbindelsen til kameraet er tabt. Venter på det…\nTjek kablet, og at kameraet er tændt."
    static let backText = "Forbundet igen."
    static let cutOffText = "Forbindelsen blev afbrudt under et billede. Det, der nåede frem, er gemt. Tag billedet igen, når kameraet er tilbage."

    /// Look every 2 s for this long, then every 5 s. The selftest makes it shorter.
    let fastFor: TimeInterval = Double(env["A7TETHER_BACKOFF_AFTER"] ?? "") ?? 60
    /// A helper that has said nothing for this long (no frames, no lines) gets the passive USB check (UsbPresence).
    let silentLimit: TimeInterval = 10
    /// A helper that has said nothing for this long while the camera is still on the bus is restarted. Doubles with
    /// every restart (at most 8 times), back to the start after 10 minutes without one. The selftest makes it shorter.
    let hangLimit: TimeInterval = Double(env["A7TETHER_HANG_AFTER"] ?? "") ?? 30

    private let lock = NSLock()
    private var lostSince: Date?  // the camera has not worked since then
    private var hadCamera = false  // a connection has worked since the app started
    private var announced = false  // the lost text is on screen
    private var keepMessage = false  // a picture was cut off: "Forbundet igen" must not hide that
    private var lastFrame = Date.distantPast
    private var lastSign = Date.distantPast  // the helper's last output of any kind
    private var framesFlowing = false
    private var missing = 0  // USB checks in a row that did not see the camera
    private var hangRestarts = 0
    private var lastHangRestart = Date.distantPast
    private var starts = 0
    private var polls = 0
    private var timer: DispatchSourceTimer?
    private var wakeObserver: NSObjectProtocol?

    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    /// Starts the 2 s stall check on the camera queue and the wake-from-sleep watch. Called once.
    func watch(on queue: DispatchQueue, check: @escaping () -> Void, wake: @escaping () -> Void) {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler(handler: check)
        t.resume()
        timer = t
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.woke()
            queue.async(execute: wake)
        }
    }

    /// For the selftest: helper starts and cheap looks for the camera so far.
    var counts: (starts: Int, polls: Int) { locked { (starts, polls) } }

    func helperStarted() { locked { starts += 1; framesFlowing = false; lastFrame = Date(); lastSign = Date(); missing = 0 } }
    func frame() { locked { framesFlowing = true; lastFrame = Date(); lastSign = Date() } }
    /// Any output from the helper (stdout or stderr): it is alive and working.
    func heard() { locked { lastSign = Date() } }
    /// Live view ran on this helper, and the helper has said nothing at all for this long.
    var quiet: TimeInterval { locked { framesFlowing ? Date().timeIntervalSince(lastSign) : 0 } }
    /// The USB check did not see the camera. True the second time in a row: only then is it gone.
    func usbMissing() -> Bool { locked { missing += 1; return missing >= 2 } }
    func usbSeen() { locked { missing = 0 } }
    /// How long a silent helper may stay silent before it is restarted (with backoff).
    var hangAfter: TimeInterval {
        locked {
            if Date().timeIntervalSince(lastHangRestart) > 600 { hangRestarts = 0 }
            return hangLimit * Double(1 << min(hangRestarts, 3))
        }
    }
    func hungRestart() { locked { hangRestarts += 1; lastHangRestart = Date() } }

    /// A try failed: the waiting starts (if it has not already).
    func failed() { locked { if lostSince == nil { lostSince = Date() } } }
    /// Waiting for the camera: looks for it are cheap (--auto-detect only).
    var waiting: Bool { locked { lostSince != nil } }
    var delay: TimeInterval {
        locked {
            guard let s = lostSince else { return 2 }
            return Date().timeIntervalSince(s) < fastFor ? 2 : 5
        }
    }
    /// A cheap look found no camera. True every 10th time: then do the full check, which also tells what is wrong.
    func poll() -> Bool { locked { polls += 1; return polls % 10 == 0 } }

    /// What to show for a lost camera: the lost text if it worked before, else the problem as it is.
    func lostText(_ problem: String) -> String {
        locked {
            if lostSince == nil { lostSince = Date() }
            guard hadCamera, problem.hasPrefix("Intet kamera") else { return problem }
            announced = true
            return Self.lostText
        }
    }

    /// Main thread. A picture was cut off and reported.
    func cutOff() { locked { keepMessage = true } }
    /// Main thread. The cut-off text is gone from the screen (a new picture, or the user clicked it).
    func cutOffDone() { locked { keepMessage = false } }

    /// Main thread. The camera works. Returns the message to show, if it was lost and is back.
    /// A picture that was cut off stays on screen, with "Forbundet igen" after it.
    func back() -> String? {
        locked {
            hadCamera = true
            let was = announced, keep = keepMessage
            lostSince = nil
            announced = false
            guard was else { return nil }
            return keep ? Self.cutOffText + " " + Self.backText : Self.backText
        }
    }

    /// The Mac woke: poll fast again, and give live view a moment before it counts as stopped.
    private func woke() {
        locked {
            if lostSince != nil { lostSince = Date() }
            lastFrame = Date()
        }
    }
}

/// Is the camera still on the USB bus? Reads only the I/O Registry, so it sends nothing on the bus and is safe
/// while a helper holds the camera. Matches the vendor and product of the camera --auto-detect saw; when those are
/// not known, any device with a still image (PTP) interface counts.
/// Selftest: A7TETHER_FAKE_USB names a file; while it exists the camera is "gone".
enum UsbPresence {
    struct Device: Equatable { let vendor: Int, product: Int }

    /// The device at a gphoto2 port such as "usb:020,007" (bus 20, address 7), read while no helper runs.
    static func device(atPort port: String) -> Device? {
        let nums = port.dropFirst(4).split(separator: ",").compactMap { Int($0) }
        guard port.hasPrefix("usb:"), nums.count == 2 else { return nil }
        var hit: Device?
        each(["IOUSBHostDevice", "IOUSBDevice"]) { s in
            guard hit == nil, let loc = int(s, "locationID"), let addr = int(s, "USB Address"),
                  loc >> 24 == nums[0], addr == nums[1], let v = int(s, "idVendor"), let p = int(s, "idProduct") else { return }
            hit = Device(vendor: v, product: p)
        }
        return hit
    }

    /// True if the camera (or, for nil, any still image device) is on the bus.
    static func present(_ d: Device?) -> Bool {
        if let fake = env["A7TETHER_FAKE_USB"] { return !FileManager.default.fileExists(atPath: fake) }
        var seen = false
        if let d {
            each(["IOUSBHostDevice", "IOUSBDevice"]) { s in
                if !seen, int(s, "idVendor") == d.vendor, int(s, "idProduct") == d.product { seen = true }
            }
        } else {
            each(["IOUSBHostInterface", "IOUSBInterface"]) { s in if !seen, int(s, "bInterfaceClass") == 6 { seen = true } }
        }
        return seen
    }

    private static func each(_ classes: [String], _ body: (io_service_t) -> Void) {
        for c in classes {
            var it: io_iterator_t = 0
            guard IOServiceGetMatchingServices(mach_port_t(MACH_PORT_NULL), IOServiceMatching(c), &it) == KERN_SUCCESS else { continue }
            while case let s = IOIteratorNext(it), s != 0 { body(s); IOObjectRelease(s) }
            IOObjectRelease(it)
        }
    }

    private static func int(_ s: io_service_t, _ key: String) -> Int? {
        (IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue
    }
}

/// `A7TETHER_SELFTEST=reconnect`, against the fakes in dev/: the camera goes and comes back in several ways.
enum ReconnectSelfTest {
    static func run(_ cam: Camera, check: (Bool, String) -> Void) {
        func onMain<T>(_ f: () -> T) -> T { DispatchQueue.main.sync(execute: f) }
        func wait(_ seconds: Double, _ cond: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if onMain(cond) { return true }
                usleep(100_000)
            }
            return false
        }
        let fm = FileManager.default
        let state = URL(fileURLWithPath: gphoto2Path).deletingLastPathComponent().appendingPathComponent("fake-state")
        func touch(_ name: String, _ text: String = "") {
            try? fm.createDirectory(at: state, withIntermediateDirectories: true)
            try? text.write(to: state.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        func remove(_ name: String) { try? fm.removeItem(at: state.appendingPathComponent(name)) }
        func live() -> Bool {
            let n = onMain { cam.framesShown }
            return wait(15) { cam.framesShown > n + 3 }
        }
        func lostShown(_ seconds: Double = 6) -> Bool {
            wait(seconds) { cam.status.hasPrefix("Forbindelsen til kameraet er tabt") && cam.frame == nil }
        }
        func back() -> Bool { wait(15) { cam.frame != nil } && live() }
        func since(_ t: Date) -> String { String(format: "%.1f s", Date().timeIntervalSince(t)) }
        let r = Reconnect.shared

        check(wait(20) { cam.frame != nil } && live(), "reconnect: live view runs")

        // (a) Unplugged: the helper ends. It is started again only when --auto-detect sees the camera.
        var starts = r.counts.starts
        var t = Date()
        touch("nocamera")
        check(lostShown(), "unplugged: noticed after \(since(t)) (\(onMain { cam.status }))")
        check(onMain { cam.settings.isEmpty }, "unplugged: old settings are not shown")
        sleep(5)
        check(r.counts.starts == starts, "unplugged: no helper start without a camera (\(r.counts.starts - starts))")
        touch("iso", "1600")  // changed on the camera while it was away
        t = Date()
        remove("nocamera")
        check(back(), "plugged in: live view back after \(since(t))")
        check(onMain { cam.message } == Reconnect.backText, "plugged in: says so (\(onMain { cam.message }))")
        check(wait(5) { cam.settings["iso"]?.current == "1600" }, "plugged in: settings read again (ISO \(onMain { cam.settings["iso"]?.current ?? "-" }))")
        check(r.counts.starts == starts + 1, "plugged in: helper started once (\(r.counts.starts - starts))")
        remove("iso")

        // (b) No camera for about 6 s, then the camera.
        starts = r.counts.starts
        var polls = r.counts.polls
        t = Date()
        touch("nocamera-until", "\(Int(Date().timeIntervalSince1970) + 6)")
        check(lostShown(), "6 s away: noticed after \(since(t))")
        check(back(), "6 s away: live view back after \(since(t))")
        check(r.counts.starts == starts + 1, "6 s away: helper started once (\(r.counts.starts - starts))")
        let looks = r.counts.polls - polls
        check(looks >= 1 && looks <= 5, "6 s away: \(looks) cheap looks for the camera")
        remove("nocamera-until")

        // Two USB looks in a row must miss the camera before it counts as gone.
        r.usbSeen()
        check(!r.usbMissing() && r.usbMissing(), "USB check: one miss is not enough, two in a row are")
        r.usbSeen()

        // (e) The helper hangs and the camera is gone from the bus (I/O Registry, faked by usb-gone).
        // --auto-detect is never run while the helper lives, so it cannot be what notices.
        t = Date()
        touch("nocamera-quiet")  // --auto-detect misses the camera after the helper has gone
        touch("usb-gone")
        touch("hang")
        check(lostShown(30), "hung helper, camera off the bus: noticed after \(since(t))")
        check(Date().timeIntervalSince(t) > r.silentLimit, "hung helper: not before \(Int(r.silentLimit)) s of silence (\(since(t)))")
        remove("hang")
        remove("usb-gone")
        remove("nocamera-quiet")
        check(back(), "hung helper: live view back after \(since(t))")

        // (f) The helper hangs, the camera is still on the bus: restarted once, never called lost.
        func watchStatus(_ seconds: Double, _ until: () -> Bool = { false }) -> Bool {  // true if "lost" showed
            var lost = false
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if onMain({ cam.status.hasPrefix("Forbindelsen til kameraet er tabt") }) { lost = true }
                if onMain(until) { break }
                usleep(100_000)
            }
            return lost
        }
        starts = r.counts.starts
        t = Date()
        touch("hang")
        let lostWhileHung = watchStatus(r.hangLimit + 14) { r.counts.starts > starts }
        check(r.counts.starts == starts + 1 && Date().timeIntervalSince(t) >= r.hangLimit,
              "silent helper, camera there: restarted after \(since(t)) (\(r.counts.starts - starts) starts)")
        check(!lostWhileHung, "silent helper, camera there: not called lost")
        sleep(4)
        check(r.counts.starts == starts + 1, "silent helper: restarted once (\(r.counts.starts - starts))")
        remove("hang")
        check(back(), "silent helper: live view back after \(since(t))")

        // (g) A long transfer of a picture taken with the camera's own button: no frames, no lines, a .part growing.
        // Even with the camera "off the bus" nothing is torn down or restarted while it lasts.
        starts = r.counts.starts
        let before = onMain { cam.shots.count }
        touch("slow-transfer")
        sleep(2)
        touch("usb-gone")
        let lostInTransfer = watchStatus(16)
        remove("usb-gone")
        check(!lostInTransfer && r.counts.starts == starts && onMain({ !cam.status.hasPrefix("Live view svarer") }),
              "long transfer without frames: no teardown (\(r.counts.starts - starts) starts, \(onMain { cam.status }))")
        check(wait(20) { cam.shots.count > before && cam.shots.first.map { !$0.id.hasPrefix("OT_ufuldstændig_") } == true },
              "long transfer: saved as a whole picture (\(onMain { cam.shots.first?.id ?? "-" }))")
        check(live(), "long transfer: live view goes on")

        // (c) The camera goes during a shot: the shot ends as failed, what came is kept, the app recovers.
        // The fake sends one whole picture first (as in a series), then the connection goes during the next.
        touch("die-on-shoot")
        let whole = onMain { cam.shots.filter { !$0.id.hasPrefix("OT_ufuldstændig_") }.count }
        onMain { cam.trigger(timer: 0) }
        check(wait(8) { !cam.busy && cam.message == Reconnect.cutOffText }, "cut off: the shot is reported as failed (\(onMain { cam.message }))")
        check(wait(10) { cam.shots.contains { $0.id.hasPrefix("OT_ufuldstændig_") && $0.files.contains { $0.pathExtension == "arw" } } },
              "cut off: the half picture is kept as OT_ufuldstændig_….arw")
        check(wait(5) { cam.shots.filter { !$0.id.hasPrefix("OT_ufuldstændig_") }.count > whole }, "cut off: the whole picture before it is saved")
        sleep(1)
        check(onMain { cam.message } == Reconnect.cutOffText, "cut off: \"er gemt\" does not replace the warning (\(onMain { cam.message }))")
        check(back(), "cut off: live view back")
        check(onMain { cam.message } == Reconnect.cutOffText + " " + Reconnect.backText, "cut off: the failure stays on screen (\(onMain { cam.message }))")
        let n = onMain { cam.shots.count }
        onMain { cam.trigger(timer: 0) }
        check(wait(20) { cam.shots.count > n && !cam.busy }, "cut off: the next picture is saved")

        // (d) No restart storm: a helper that ends at once is started every 2 s, after A7TETHER_BACKOFF_AFTER every 5 s.
        sleep(3)  // let the picture above finish
        starts = r.counts.starts
        touch("crash")
        sleep(16)
        let k = r.counts.starts - starts
        check(k >= 3 && k <= 5, "crashing helper: \(k) starts in 16 s (want 3 to 5)")
        remove("crash")
        check(back(), "crashing helper: live view back when it works again")

        // Wake from sleep: look for the camera at once, also when the looks are 5 s apart.
        touch("nocamera")
        check(lostShown(), "before sleep: camera gone")
        sleep(UInt32(r.fastFor) + 2)
        polls = r.counts.polls
        onMain { NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared) }
        check(wait(1.5) { r.counts.polls > polls }, "after sleep: looks for the camera at once")
        t = Date()
        remove("nocamera")
        check(back(), "after sleep: live view back after \(since(t))")
        check(!fm.fileExists(atPath: state.appendingPathComponent("usb-while-live").path),
              "gphoto2 never ran while the helper held the camera (\((try? String(contentsOf: state.appendingPathComponent("usb-while-live"), encoding: .utf8)) ?? ""))")
        for f in ["nocamera", "nocamera-until", "nocamera-quiet", "hang", "crash", "die-on-shoot", "iso", "usb-gone", "slow-transfer"] { remove(f) }

        // A half file is moved in one step: if the move fails it stays a .part, never a normal picture name.
        let tmp = fm.temporaryDirectory.appendingPathComponent("ot-half-\(getpid())")
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        let part = tmp.appendingPathComponent("DSC09999.ARW.part")
        try? Data([1, 2, 3]).write(to: part)
        let moved = Camera.moveIn([part], to: tmp.appendingPathComponent("findes-ikke"), prefix: "OT_ufuldstændig_") {
            $0.deletingPathExtension().pathExtension }
        check(moved.isEmpty && fm.fileExists(atPath: part.path) && !fm.fileExists(atPath: tmp.appendingPathComponent("DSC09999.ARW").path),
              "half file: a failed move leaves the .part as it was")
        try? fm.removeItem(at: tmp)
    }
}
