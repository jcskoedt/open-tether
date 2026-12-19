import AppKit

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
    /// Live view that stops for this long without the helper ending is checked with --auto-detect.
    let silentLimit: TimeInterval = 6

    private let lock = NSLock()
    private var lostSince: Date?  // the camera has not worked since then
    private var hadCamera = false  // a connection has worked since the app started
    private var announced = false  // the lost text is on screen
    private var keepMessage = false  // a picture was cut off: "Forbundet igen" must not hide that
    private var lastFrame = Date.distantPast
    private var framesFlowing = false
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

    func helperStarted() { locked { starts += 1; framesFlowing = false; lastFrame = Date() } }
    func frame() { locked { framesFlowing = true; lastFrame = Date() } }
    /// The camera is there after all (live view only paused): look again after another quiet spell.
    func calm() { locked { lastFrame = Date() } }
    /// Live view was running and has stopped for a while, but the helper has not ended.
    var stalled: Bool { locked { framesFlowing && Date().timeIntervalSince(lastFrame) > silentLimit } }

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

    /// Main thread. The camera works. Returns the message to show, if it was lost and is back.
    func back(_ message: String) -> String? {
        locked {
            hadCamera = true
            let was = announced, keep = keepMessage
            lostSince = nil
            announced = false
            keepMessage = false
            guard was else { return nil }
            return keep && !message.isEmpty ? message + " " + Self.backText : Self.backText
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

        // (e) The helper hangs: live view stops, the helper does not end, the camera is gone.
        t = Date()
        touch("nocamera-quiet")  // only --auto-detect misses the camera; the helper just stops sending
        touch("hang")
        check(lostShown(25), "hung helper: noticed after \(since(t))")
        remove("hang")
        remove("nocamera-quiet")
        check(back(), "hung helper: live view back after \(since(t))")

        // (c) The camera goes during a shot: the shot ends as failed, what came is kept, the app recovers.
        touch("die-on-shoot")
        onMain { cam.trigger(timer: 0) }
        check(wait(8) { !cam.busy && cam.message == Reconnect.cutOffText }, "cut off: the shot is reported as failed (\(onMain { cam.message }))")
        check(wait(10) { cam.shots.contains { $0.id.hasPrefix("OT_ufuldstændig_") } }, "cut off: the half picture is kept")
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
        for f in ["nocamera", "nocamera-until", "nocamera-quiet", "hang", "crash", "die-on-shoot", "iso"] { remove(f) }
    }
}
