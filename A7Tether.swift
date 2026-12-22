// Open Tether: live view, shutter, camera settings and picture folders for a Sony A7 II, and other cameras, over USB.
// a7live (a7live.c) keeps the live view, shutter and transfers; gphoto2 (bundled in the app by build.sh) reads and changes settings.
// Every other camera uses camlive (camlive.c, libgphoto2) for all of it: see dev/camlive-protocol.md.
// Test without a camera: A7TETHER_GPHOTO2 and A7TETHER_LIVE=<fake scripts> A7TETHER_ROOT=<photo folder>.
import SwiftUI
import AppKit
import ImageIO

let env = ProcessInfo.processInfo.environment
/// build.sh puts gphoto2, libgphoto2 and its camera and port drivers inside the app, so no Homebrew is needed.
/// Contents/Frameworks/camlibs and iolibs are the drivers; CAMLIBS and IOLIBS tell libgphoto2 where they are.
let bundledFrameworks = Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks")
let bundledGphoto2 = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/gphoto2").path
let gphoto2Path: String = {
    if let path = env["A7TETHER_GPHOTO2"] { return path }
    // A build without the bundled copy (an old build.sh) still finds Homebrew's.
    if FileManager.default.isExecutableFile(atPath: bundledGphoto2) { return bundledGphoto2 }
    return "/opt/homebrew/bin/gphoto2"
}()
/// gphoto2 translates its messages to the Mac's language; the app looks for the English ones.
/// Every child (gphoto2, a7live, camlive) gets the bundled driver folders, unless set from outside.
let gphoto2Env: [String: String] = {
    var e = env.merging(["LC_ALL": "C", "LANGUAGE": "C"]) { $1 }
    for (key, folder) in [("CAMLIBS", "camlibs"), ("IOLIBS", "iolibs")] where e[key] == nil {
        let dir = bundledFrameworks.appendingPathComponent(folder).path
        if FileManager.default.fileExists(atPath: dir) { e[key] = dir }
    }
    return e
}()
/// The helper inside the app that holds the connection: live view, shutter and picture transfer.
let livePath = env["A7TETHER_LIVE"] ?? Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/a7live").path
/// The general helper for every other camera (all brands, through libgphoto2). Same job, same way of talking.
let camlivePath = env["A7TETHER_CAMLIVE"] ?? Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/camlive").path
/// camlive also for the A7 II, to test it with the real camera.
let forceGeneric = env["A7TETHER_FORCE_GENERIC"] == "1"
/// Where all pictures live: one folder per shoot inside this one.
let photoRootFolder: URL = {
    if let root = env["A7TETHER_ROOT"] { return URL(fileURLWithPath: root, isDirectory: true) }
    // ~/Pictures/Open Tether, or ~/Pictures/A7 Tether for someone who used the app under its old name (Rename.swift).
    return appFolder(in: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true))
}()

/// Choices the app remembers. Self-tests use their own, so they never change the user's.
/// The first launch under the new name copies the choices from A7 Tether (Rename.swift).
let prefs: UserDefaults = {
    let testSuite = "io.github.jcskoedt.opentether.test"
    guard env["A7TETHER_SELFTEST"] != nil || env["A7TETHER_TESTPREFS"] != nil, let d = UserDefaults(suiteName: testSuite) else {
        if Bundle.main.bundleIdentifier != oldPrefsDomain { copyOldPrefs(into: .standard) }
        return .standard
    }
    // Nothing from an earlier run may decide this one.
    d.removePersistentDomain(forName: testSuite)
    return d
}()

struct CameraSetting {
    var name: String
    var label = ""
    var readonly = false
    var current = ""
    var choices: [String] = []
}

struct EditableSetting: Identifiable {
    let name: String
    let title: String
    var only: [String]?  // show just these of the camera's choices
    var id: String { name }
}

struct Shot: Identifiable {
    let id: String
    let files: [URL]
    /// RAW and JPEG with the same name are one shot. Other files, such as a TIFF export, stand alone.
    static func groupName(_ url: URL) -> String {
        Camera.rawExts.union(["jpg", "jpeg"]).contains(url.pathExtension.lowercased())
            ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent
    }
    private static let jpeg: Set<String> = ["jpg", "jpeg"]
    private static let plain: Set<String> = ["jpg", "jpeg", "png", "heic", "tif", "tiff"]
    var display: URL { files.first { Self.jpeg.contains($0.pathExtension.lowercased()) } ?? files[0] }
    var hasJpeg: Bool { files.contains { Self.jpeg.contains($0.pathExtension.lowercased()) } }
    var hasRaw: Bool { files.contains { !Self.plain.contains($0.pathExtension.lowercased()) } }
}

enum CropGuide: String, CaseIterable, Identifiable {
    case off = "Ingen beskæring", square = "1:1", fourFive = "4:5", nineSixteen = "9:16", sixteenNine = "16:9"
    var id: String { rawValue }
    var ratio: CGFloat? {
        switch self {
        case .off: return nil
        case .square: return 1
        case .fourFive: return 4.0 / 5.0
        case .nineSixteen: return 9.0 / 16.0
        case .sixteenNine: return 16.0 / 9.0
        }
    }
}

/// The current live view picture. Separate from Camera, so 25 frames a second only redraw the picture itself.
final class LiveFrame: ObservableObject {
    @Published var image: NSImage?
}

final class Camera: ObservableObject {
    static let shared = Camera()
    static let editable = [
        EditableSetting(name: "iso", title: "ISO"),
        EditableSetting(name: "shutterspeed", title: "Tid"),
        EditableSetting(name: "f-number", title: "Blænde"),
        EditableSetting(name: "exposurecompensation", title: "Komp."),
        EditableSetting(name: "whitebalance", title: "Hvidbal."),
        EditableSetting(name: "capturemode", title: "Optagelse",
                        only: ["Single Shot", "Continuous Low Speed", "Burst"]),
    ]
    /// RAW files from all brands.
    static let rawExts: Set<String> = ["arw", "dng", "cr2", "cr3", "crw", "nef", "nrw", "raf", "orf", "rw2", "pef", "srw",
                                       "3fr", "iiq", "x3f", "erf", "mrw"]
    static let imageExts: Set<String> = rawExts.union(["jpg", "jpeg", "heic", "tif", "tiff", "png"])

    let live = LiveFrame()
    var frame: NSImage? { live.image }
    @Published private(set) var connected = false
    @Published var status = "Starter…"
    @Published var message = ""
    @Published var busy = false
    @Published var countdown: Int?
    @Published var settings: [String: CameraSetting] = [:]
    /// What the app knows about the camera (the connected one, or the last one), saved per model.
    @Published private(set) var profile: CameraProfile?
    /// The camera runs on camlive, the general helper: the menus show exactly the camera's own choices.
    @Published private(set) var generic = false
    /// The lens on the camera, known from the newest picture.
    @Published private(set) var lens: Lens?
    private var asked: (name: String, value: String, title: String)?  // main thread; a change the helper is making
    @Published var lastShot: Shot?
    @Published var lastThumb: NSImage?
    @Published var shownShot: Shot?
    @Published var shownPhoto: NSImage?
    /// Preview of a RAW file that is still on its way from the camera.
    @Published var arriving: NSImage?
    /// The newest picture, large, for "Seneste billede". First the preview, then the full picture.
    @Published private(set) var latestPhoto: NSImage?
    @Published private(set) var latestShot: Shot?
    private var latestLoaded: URL?
    /// Pictures in the folder new pictures are saved in, newest first.
    var shots: [Shot] { PhotoStore.shared.shots(in: PhotoStore.shared.activeFolder) }
    /// Copies saved with a look in the same folder.
    var lookShots: [Shot] { PhotoStore.shared.shots(in: PhotoStore.lookKey(PhotoStore.shared.activeFolder)) }

    /// Live frames shown so far (main thread). Not published, so it does not redraw the window.
    var framesShown = 0

    private let queue = DispatchQueue(label: "camera")
    private var helper: Process?
    private var helperInput: FileHandle?
    private var helperLine = Data()
    private var changing = false  // main thread; a setting is being changed
    private var timerRun = 0  // main thread; a cancelled timer must not go on in the next one
    private var shotNumber = 0  // main thread; tells a late timeout which picture it belongs to
    private var buffer = Data()
    private var liveLog = Data()
    private var pausedLive = false
    private var shuttingDown = false
    private var started = false
    private var settingsLoaded = false
    private var retryScheduled = false
    private var found: FoundCamera?  // camera queue; the camera gphoto2 --auto-detect saw
    private var testing = false  // main thread; the camera is being tested, tell what was found
    private var liveMeasured = false  // main thread; live view speed measured on this connection
    private var noCard = false  // main thread; camlive said the camera has no memory card: pictures are only on the Mac
    private var helperIsGeneric = false  // camera queue; the running helper is camlive
    private var shotUntil = Date.distantPast  // camera queue; a shot may still be going on until then (shutter time + 30 s)
    private var usbDevice: UsbPresence.Device?  // camera queue; the camera on the bus, as the I/O Registry knows it
    private var usbCheck = false  // camera queue; the passive USB check saw the camera when the helper started
    private var cutOffShown = false  // main thread; the cut-off text is on screen until a new picture or a click

    var photoRoot: URL { photoRootFolder }

    /// Pictures from the camera land here first, then move to the active folder.
    private var cameraInbox: URL { photoRoot.appendingPathComponent(".fra-kamera", isDirectory: true) }

    static func today() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    func start() {
        PhotoStore.shared.reload()
        if let mode = env["A7TETHER_SELFTEST"], !started { SelfTest.run(self, mode: mode) }
        queue.async {
            guard !self.started else { return }
            self.started = true
            self.rescueHalfFiles()
            self.collectFromCamera()  // left by a session that was cut off; shown also without a camera
            guard FileManager.default.isExecutableFile(atPath: gphoto2Path) else {
                self.setStatus("Appen mangler en del (gphoto2). Byg den igen med build.sh.")
                return
            }
            guard FileManager.default.isExecutableFile(atPath: livePath) else {
                self.setStatus("Appen mangler en del (a7live). Byg den igen med build.sh.")
                return
            }
            self.killLeftoverLiveView()
            Reconnect.shared.watch(on: self.queue, check: { self.checkStall() }, wake: { self.woke() })
            self.startLive()
        }
    }

    // MARK: Live view (a7live streams MJPEG to stdout and reports pictures on stderr)

    private func startLive() {
        guard helper == nil, !pausedLive, !shuttingDown else { return }
        if found == nil {
            let waiting = Reconnect.shared.waiting  // the status says what is wrong; keep it
            if !waiting { setStatus("Leder efter kameraet…") }
            // No killall here: this runs every few seconds while waiting, and must not disturb other apps' imports.
            if let f = FoundCamera(autoDetect: runOnce(["--auto-detect"], timeout: 15)) {
                found = f
                usbDevice = UsbPresence.device(atPort: f.port)
                let general = forceGeneric || !f.isA7II
                DispatchQueue.main.async { self.met(f, general: general) }
            } else if waiting, !Reconnect.shared.poll() {
                scheduleRetry()  // a cheap look: no camera yet
                return
            }
        }
        // A camera --auto-detect did not see goes the A7 II way, which also tells what is wrong.
        let general = found.map { forceGeneric || !$0.isA7II } ?? false
        if found == nil { DispatchQueue.main.async { self.generic = false } }  // a7live: its own SET commands
        helperIsGeneric = general
        if general, !settingsLoaded {
            guard FileManager.default.isExecutableFile(atPath: camlivePath) else {
                setStatus("Appen mangler en del (camlive), som andre kameraer end A7 II bruger. Byg den igen med build.sh.")
                return
            }
            settingsLoaded = true  // camlive reports them itself
            DispatchQueue.main.async { self.settings = [:] }
        }
        if !settingsLoaded {
            setStatus("Leder efter kameraet…")
            // Frees the camera from macOS only when one was seen: else it is just the look that says what is wrong.
            let log = found == nil ? runOnce(["--list-all-config"], timeout: 40) : run(["--list-all-config"], timeout: 40)
            var parsed = Self.parseConfig(log)
            // Right after it is switched on, the camera answers with empty values; ask once more.
            if Self.editable.contains(where: { parsed[$0.name]?.current.hasPrefix("Unknown value") == true }) {
                usleep(1_000_000)
                let again = Self.parseConfig(run(["--list-all-config"], timeout: 40))
                if !again.isEmpty { parsed = again }
            }
            if parsed.isEmpty, let problem = Self.connectionProblem(log) {
                cameraLost(problem)
                return
            }
            settingsLoaded = true
            DispatchQueue.main.async {
                self.settings = parsed
                if let newest = self.shots.first?.display { self.queue.async { self.noteLens(newest) } }
            }
        }
        collectFromCamera()
        rescueHalfFiles()
        try? FileManager.default.createDirectory(at: cameraInbox, withIntermediateDirectories: true)
        releaseCamera()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: general ? camlivePath : livePath)
        p.environment = gphoto2Env.merging(["A7TETHER_INCOMING": cameraInbox.path]) { $1 }
        let out = Pipe(), err = Pipe(), input = Pipe()
        p.standardInput = input
        p.standardOutput = out
        p.standardError = err
        buffer = Data()
        liveLog = Data()
        helperLine = Data()
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            Reconnect.shared.heard()
            self?.queue.async { self?.consume(d, from: p) }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            Reconnect.shared.heard()
            self?.queue.async {
                guard let self, self.helper === p else { return }
                self.liveLog = Data((self.liveLog + d).suffix(20_000))
                self.helperLine.append(d)
                while let end = self.helperLine.firstIndex(of: 10) {
                    self.helperSaid(String(decoding: self.helperLine[..<end], as: UTF8.self))
                    self.helperLine = Data(self.helperLine[(end + 1)...])
                }
            }
        }
        p.terminationHandler = { [weak self] proc in
            self?.queue.async { self?.liveEnded(proc) }
        }
        do {
            try p.run()
            helper = p
            helperInput = input.fileHandleForWriting
            Reconnect.shared.helperStarted()
            usbCheck = UsbPresence.present(usbDevice)  // not seen now: the check cannot be trusted for this camera
            setStatus("Starter live view…")
        } catch {
            setStatus("Kunne ikke starte live view: \(error.localizedDescription)")
        }
    }

    private func helperSaid(_ line: String) {
        let word = line.prefix { $0 != " " }, rest = String(line.dropFirst(word.count + 1))
        switch word {
        case "PRESSED":
            shotUntil = max(shotUntil, Date().addingTimeInterval(30))  // also the camera's own button
            DispatchQueue.main.async { if self.busy { self.message = "Klik. Henter billedet…" } }
        case "NOFOCUS":
            DispatchQueue.main.async {
                guard self.generic else { self.message = "Kameraet kan ikke finde fokus…"; return }
                // From camlive it is final: no picture comes, so the shot is over now (and no time-out replaces this).
                if self.busy, !self.changing { self.shotArrived() }
                self.message = "Kameraet kunne ikke finde fokus. Prøv igen, eller brug manuel fokus."
            }
        case "PREVIEW":
            let img = Self.loadImage(URL(fileURLWithPath: rest), maxPixels: 2400)
            try? FileManager.default.removeItem(atPath: rest)
            DispatchQueue.main.async {
                self.newPicture()
                self.arriving = img
                self.shotArrived()
                self.message = "Gemmer billedet…"
            }
        case "SAVED":
            DispatchQueue.main.async { self.newPicture(); self.shotArrived(); self.shutterWorked() }
        case "BATCH":
            collectFromCamera()
        case "STATE":
            let values = Dictionary(rest.split(separator: " ").compactMap { pair -> (String, String)? in
                let p = pair.split(separator: "=", maxSplits: 1)
                return p.count == 2 ? (String(p[0]), String(p[1])) : nil
            }, uniquingKeysWith: { $1 })
            DispatchQueue.main.async { self.cameraSays(values) }
        case "SETDONE":
            DispatchQueue.main.async { self.settingDone() }
        case "CAMERA":  // camlive from here on
            setStatus("Forbundet til \(rest). Starter live view…")
        case "SETTING":
            guard let s = Self.parseSetting(rest) else { break }
            DispatchQueue.main.async { self.settings[s.name] = s }
        case "LIVEVIEW":
            let fps = rest.hasPrefix("ok ") ? Double(rest.dropFirst(3)) ?? 0 : nil
            DispatchQueue.main.async {
                if fps == nil {
                    // No pictures will come, but shots and settings still work.
                    self.connected = true
                    self.cameraBack()
                    self.status = "Kameraet giver ikke live view over USB. Du kan stadig tage billeder og styre det herfra."
                }
                self.liveViewTested(fps: fps, reason: fps == nil ? String(rest.dropFirst(5)) : nil)
            }
        case "Error:":
            guard Self.connectionProblem(line) == nil else { break }  // told when the helper stops
            DispatchQueue.main.async {
                guard self.generic else { return }
                // An error during a shot ends it at once; shotArrived also keeps the time-out from replacing the message.
                if self.busy, !self.changing { self.shotArrived() }
                if rest.hasPrefix("No memory card") {
                    self.noCard = true
                    self.message = "Intet hukommelseskort i kameraet: billedet gemmes kun på Mac'en."
                } else {
                    self.message = "Fejl fra kameraet: \(rest.prefix(140))"
                }
            }
        case "DISKFULL":
            fetchFailed("Der er ikke plads på Mac'en. Frigør plads, og lad kameraet være tændt, så hentes billedet.")
        case "FAILED":
            fetchFailed("Et billede kunne ikke hentes (\(rest)). Tjek kablet, og tag det igen.")
        default:
            break
        }
    }

    private func fetchFailed(_ text: String) {
        DispatchQueue.main.async {
            self.arriving = nil
            self.shotArrived()
            self.message = text
        }
    }

    private func consume(_ d: Data, from p: Process) {
        guard helper === p else { return }
        buffer.append(d)
        let soi = Data([0xFF, 0xD8, 0xFF]), eoi = Data([0xFF, 0xD9])
        var latest: Data?
        while true {
            guard let s = buffer.range(of: soi) else {
                buffer = Data(buffer.suffix(2))
                break
            }
            guard let e = buffer.range(of: eoi, in: s.upperBound..<buffer.endIndex) else {
                buffer = buffer.subdata(in: s.lowerBound..<buffer.endIndex)
                break
            }
            latest = buffer.subdata(in: s.lowerBound..<e.upperBound)
            buffer = buffer.subdata(in: e.upperBound..<buffer.endIndex)
        }
        if buffer.count > 30_000_000 { buffer = Data() }
        if let f = latest, let img = NSImage(data: f) {
            Reconnect.shared.frame()
            DispatchQueue.main.async {
                self.live.image = img
                self.framesShown += 1
                if !self.generic, !self.liveMeasured {
                    // a7live does not report its speed: count the pictures shown in 2 seconds.
                    self.liveMeasured = true
                    let n = self.framesShown
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        self.liveViewTested(fps: Double(self.framesShown - n) / 2, reason: nil)
                    }
                }
                if !self.connected { self.connected = true; self.cameraBack() }
                if self.status != "Live view" { self.status = "Live view" }
            }
        }
    }

    private func liveEnded(_ proc: Process) {
        guard helper === proc else { return }
        helper = nil
        helperInput = nil
        collectFromCamera()
        keepWhatCame()
        if shuttingDown || pausedLive { return }
        let log = String(decoding: liveLog, as: UTF8.self)
        if let problem = Self.connectionProblem(log) {
            cameraLost(problem)
        } else if FoundCamera(autoDetect: runOnce(["--auto-detect"], timeout: 5)) == nil {
            cameraLost(Self.connectionProblem("No camera found") ?? "")  // unplugged or switched off
        } else {
            // Often just the camera needing a moment after a shot; retrying fixes it.
            setStatus("Venter på live view fra kameraet… (\(Self.lastErrorLine(log)))")
            DispatchQueue.main.async { self.live.image = nil; self.connected = false }
            scheduleRetry()
        }
    }

    private func cameraLost(_ text: String) {
        settingsLoaded = false
        found = nil  // maybe another camera next time
        usbDevice = nil
        setStatus(Reconnect.shared.lostText(text))
        DispatchQueue.main.async {
            self.live.image = nil
            self.connected = false
            self.settings = [:]
        }
        scheduleRetry()
    }

    private func scheduleRetry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        Reconnect.shared.failed()
        queue.asyncAfter(deadline: .now() + Reconnect.shared.delay) {  // 2 s, after a minute 5 s
            self.retryScheduled = false
            self.startLive()
        }
    }

    // MARK: Reconnect (when and what to say is in Reconnect.swift)

    /// Camera queue. The helper is gone: keep what came, and report a picture that was cut off as failed.
    private func keepWhatCame() {
        let cut = partSize() != nil
        rescueHalfFiles()
        DispatchQueue.main.async {
            self.arriving = nil
            if cut || (self.busy && !self.changing) {
                Reconnect.shared.cutOff()
                self.fetchFailed(Reconnect.cutOffText)
                self.cutOffShown = true
            }
        }
    }

    /// Main thread. A new picture is on its way or saved: the cut-off text has done its job.
    private func newPicture() {
        guard cutOffShown else { return }
        cutOffShown = false
        Reconnect.shared.cutOffDone()
    }

    /// Main thread. The user clicked the status line: a cut-off text has been seen and goes away.
    func cutOffSeen() {
        guard cutOffShown else { return }
        newPicture()
        message = ""
    }

    /// Camera queue. A picture is on its way: the camera and the helper must be left alone.
    private func transferring() -> Bool {
        Date() < shotUntil || partSize() != nil
            || Self.files(in: cameraInbox).contains { Self.imageExts.contains($0.pathExtension.lowercased()) }
    }

    /// Camera queue, every 2 s. The helper runs but has gone silent (no frames, no lines). Nothing here talks on
    /// the USB bus: the helper holds the camera. Never while a picture is on its way or the helper spoke in the last 10 s.
    /// - Camera no longer on the bus (I/O Registry, two looks in a row): stop the helper and wait for the camera.
    /// - Camera still there, helper silent for long: restart the helper (with backoff), without calling the camera lost.
    private func checkStall() {
        guard let p = helper, p.isRunning, !pausedLive, !shuttingDown else { return }
        let r = Reconnect.shared
        guard !transferring(), r.quiet > r.silentLimit else { r.usbSeen(); return }
        if usbCheck, !UsbPresence.present(usbDevice) {
            guard r.usbMissing() else { return }
            setStatus(Reconnect.lostText)
            stopLive()  // still waits for a picture on its way
            keepWhatCame()
            cameraLost(Self.connectionProblem("No camera found") ?? "")
            return
        }
        r.usbSeen()
        guard r.quiet > r.hangAfter else { return }
        r.hungRestart()
        setStatus("Live view svarer ikke. Starter det igen…")
        stopLive()
        keepWhatCame()
        DispatchQueue.main.async { self.live.image = nil; self.connected = false }
        scheduleRetry()
    }

    /// Camera queue. The Mac woke from sleep: look for the camera at once.
    private func woke() {
        guard helper == nil, !pausedLive, !shuttingDown else { return }
        startLive()
    }

    /// Main thread. Live view (or the camera) works again.
    private func cameraBack() {
        if let m = Reconnect.shared.back() { message = m }
    }

    /// Half files from a connection that was cut off are kept under a name that says so: the start of a RAW
    /// file holds a usable preview, and it may be all there is of that picture.
    private func rescueHalfFiles() {
        let fm = FileManager.default
        var half: [URL] = []
        for f in (try? fm.contentsOfDirectory(at: cameraInbox, includingPropertiesForKeys: [.fileSizeKey])) ?? [] {
            if f.lastPathComponent.hasPrefix(".preview-") { try? fm.removeItem(at: f) }
            guard f.pathExtension == "part" else { continue }
            if (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 1 == 0 { try? fm.removeItem(at: f); continue }
            half.append(f)
        }
        guard !half.isEmpty else { return }
        // Straight from X.ARW.part to OT_ufuldstændig_….arw: if that fails, it stays a .part and is never taken
        // for a whole picture.
        PhotoStore.shared.withActiveFolder { dir in
            for f in half { _ = Self.moveIn([f], to: dir, prefix: "OT_ufuldstændig_") { $0.deletingPathExtension().pathExtension } }
        }
        DispatchQueue.main.async { PhotoStore.shared.reload() }
    }

    /// Bytes fetched so far of the picture on its way; nil if none is.
    private func partSize() -> Int? {
        let parts = ((try? FileManager.default.contentsOfDirectory(atPath: cameraInbox.path)) ?? []).filter { $0.hasSuffix(".part") }
        guard !parts.isEmpty else { return nil }
        return parts.reduce(0) { sum, name in
            let a = try? FileManager.default.attributesOfItem(atPath: cameraInbox.appendingPathComponent(name).path)
            return sum + ((a?[.size] as? Int) ?? 0)
        }
    }

    private func stopLive() {
        guard let p = helper else { return }
        helper = nil
        helperInput = nil
        // SIGTERM when quitting: a7live then also waits for a picture just being taken.
        if p.isRunning { if shuttingDown { p.terminate() } else { p.interrupt() } }
        // Never cut off a picture on its way: only give up when nothing has moved for a while.
        // camlive retries a picture for up to 20 s (30 s on SIGTERM), and a long exposure is not cut off either.
        let patience: Double = helperIsGeneric ? (shuttingDown ? 35 : 25) : 20
        let until = helperIsGeneric ? shotUntil : .distantPast
        var lastMove = Date(), seen: String?
        while p.isRunning && (Date().timeIntervalSince(lastMove) < patience || Date() < until) {
            usleep(50_000)
            let state = "\(partSize() ?? -1) \(Self.files(in: cameraInbox).count)"
            if state != seen { seen = state; lastMove = Date() }
        }
        if p.isRunning { kill(p.processIdentifier, SIGKILL); usleep(500_000) }
        collectFromCamera()
        DispatchQueue.main.async { self.arriving = nil }
    }

    /// Moves the pictures a7live has fetched into the active folder and shows them.
    private func collectFromCamera() {
        let waiting = Dictionary(grouping: Self.files(in: cameraInbox)
            .filter { Self.imageExts.contains($0.pathExtension.lowercased()) }) {
                $0.deletingPathExtension().lastPathComponent }
        guard !waiting.isEmpty else { return }
        let shot = PhotoStore.shared.withActiveFolder { dir -> Shot? in
            var newest: Shot?
            for (_, files) in waiting.sorted(by: { $0.key < $1.key }) {
                let saved = Self.moveIn(files, to: dir, prefix: "OT_")
                if let f = saved.first { newest = Shot(id: f.deletingPathExtension().lastPathComponent, files: saved) }
            }
            return newest
        }
        guard let shot else {
            fetchFailed("Billedet er hentet, men kunne ikke lægges i mappen. Det ligger i .fra-kamera og prøves igen.")
            return
        }
        noteLens(shot.display)
        let thumb = Self.loadThumb(shot.display, maxPixels: 400)
        let count = waiting.count
        DispatchQueue.main.async {
            self.shotArrived()
            PhotoStore.shared.reload {
                self.arriving = nil
                self.lastShot = shot
                self.lastThumb = thumb
                if !self.cutOffShown { self.message = (count == 1 ? shot.id : "\(count) billeder") + " er gemt i \(shot.display.deletingLastPathComponent().lastPathComponent)"
                    + (self.noCard ? " (kun på Mac'en: intet hukommelseskort i kameraet)" : "") }
                self.refreshLatest()
            }
        }
    }

    // MARK: Camera settings (B)

    /// Main thread. The camera's own values, at the start and whenever something changes, also on its wheels.
    private func cameraSays(_ v: [String: String]) {
        func put(_ name: String, _ current: String?, _ choices: [String]) {
            guard let current else { return }
            var s = settings[name] ?? CameraSetting(name: name)
            s.current = current
            s.readonly = false
            if !choices.isEmpty { s.choices = choices }
            settings[name] = s
        }
        put("iso", v["iso"].map { $0 == "0" ? "Auto ISO" : $0 }, Limits.iso)
        put("shutterspeed", v["shutter"].map(Self.shutterText), Limits.shutter)
        put("whitebalance", v["wb"].flatMap { c in Limits.whiteBalance.first { String($0.1) == c }?.0 }, Limits.whiteBalance.map(\.0))
        put("capturemode", v["drive"].map { c in Limits.drive.first { String($0.1) == c }?.0 ?? "Andet" }, Limits.drive.map(\.0))
        put("expprogram", v["program"].flatMap(Int.init).map(Limits.program), [])
        if let b = v["battery"].flatMap(Int.init), (0...100).contains(b) { put("batterylevel", "\(b)%", []) }
        if let f = v["f"].flatMap(Double.init) {
            if f > 0, var l = lens, f < l.wide * 0.97 || f > l.narrow * 1.03 {
                // Another lens, or one that closes further than assumed.
                if f < l.wide * 0.97 { lens = nil } else { l.narrow = f; l.remember(); lens = l }
            }
            put("f-number", f > 0 ? Limits.fText(f) : "f/0", (lens?.stops ?? Limits.stops).map(Limits.fText))
        }
    }

    /// "300/10" -> "30", "1/125" -> "1/125", "13/10" -> "13/10": the same texts as in the menu.
    static func shutterText(_ raw: String) -> String {
        let p = raw.split(separator: "/").compactMap { Int($0) }
        guard p.count == 2, p[0] > 0, p[1] > 0 else { return "Bulb" }
        return p[0] % p[1] == 0 ? String(p[0] / p[1]) : raw
    }

    /// Any thread but main. Reads which lens took the picture.
    private func noteLens(_ picture: URL) {
        guard let found = Lens(picture: picture) else { return }
        DispatchQueue.main.async {
            guard !self.generic, found != self.lens else { return }  // camlive's choices are the camera's own
            self.lens = found
            self.settings["f-number"]?.choices = found.stops.map(Limits.fText)
        }
    }

    private static func helperCommand(_ name: String, _ value: String) -> String? {
        switch name {
        case "iso": return "iso " + (value == "Auto ISO" ? "0" : value)
        case "shutterspeed": return "shutter \(seconds(value))"
        case "f-number": return "f \(Limits.fNumber(value))"
        case "whitebalance": return Limits.whiteBalance.first { $0.0 == value }.map { "wb \($0.1)" }
        case "capturemode": return Limits.drive.first { $0.0 == value }.map { "drive \($0.1)" }
        default: return nil
        }
    }

    private func settingDone() {
        guard let a = asked else { return }
        asked = nil
        changing = false
        busy = false
        let now = settings[a.name]?.current ?? ""
        guard now != a.value else { message = "\(a.title): \(shownSetting(a.name, now))"; return }
        message = "\(a.title) er \(shownSetting(a.name, now)). Kameraet kan ikke komme til \(shownSetting(a.name, a.value)) lige nu."
        if !generic, a.name == "f-number", Limits.fNumber(now) > 0 {
            if Limits.fNumber(a.value) < Limits.fNumber(now) {
                message = "Blænde \(now) er så åben, som objektivet kan blive her."
            } else if var l = lens {  // now we know how far it closes
                l.narrow = Limits.fNumber(now)
                l.remember()
                lens = l
                settings["f-number"]?.choices = l.stops.map(Limits.fText)
            }
        }
    }

    func change(_ name: String, to value: String, title: String) {
        guard !busy, countdown == nil else { return }
        busy = true
        changing = true
        message = "Sætter \(title) til \(shownSetting(name, value))…"
        if let command = generic ? "\(name) \(value)" : Self.helperCommand(name, value) {
            asked = (name, value, title)
            queue.async {
                let sent = self.helper?.isRunning == true
                    && (try? self.helperInput?.write(contentsOf: Data("SET \(command)\n".utf8))) != nil
                DispatchQueue.main.asyncAfter(deadline: .now() + (sent ? 25 : 0)) {
                    guard let a = self.asked, a.name == name, a.value == value else { return }
                    self.asked = nil
                    self.changing = false
                    self.busy = false
                    self.message = "Kameraet svarede ikke. Prøv igen."
                }
            }
            return
        }
        queue.async {
            self.pausedLive = true
            self.stopLive()
            let log = self.run(["--set-config-value", "\(name)=\(value)", "--get-config", name], timeout: 25)
            var parsed = Self.parseConfig(log, fallbackName: name)
            if let s = parsed[name], s.current != value {
                // The camera can be slow to report a change it did accept (drive mode).
                usleep(700_000)
                let again = Self.parseConfig(self.run(["--get-config", name], timeout: 25), fallbackName: name)
                if let s = again[name] { parsed[name] = s }
            }
            self.pausedLive = false
            self.startLive()
            DispatchQueue.main.async {
                self.changing = false
                self.busy = false
                if let s = parsed[name] {
                    self.settings[name] = s
                    self.message = s.current == value
                        ? "\(title): \(shownValue(value))"
                        : "\(title) er \(shownValue(s.current)). Kameraet tog ikke imod \(shownValue(value)) (tjek programhjulet)."
                } else {
                    self.message = "Kunne ikke ændre \(title): \(Self.lastErrorLine(log))"
                }
            }
        }
    }

    /// Main thread. What a menu offers: on camlive all the camera's own choices, on the A7 II the ones that work.
    func menuChoices(_ item: EditableSetting) -> [String] {
        let all = settings[item.name]?.choices ?? []
        guard !generic, let only = item.only else { return all }
        return all.filter(only.contains)
    }

    /// camlive's `SETTING {"key":"iso","current":"800","choices":[...],"readonly":false}`.
    static func parseSetting(_ json: String) -> CameraSetting? {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let key = o["key"] as? String, !key.isEmpty else { return nil }
        return CameraSetting(name: key, readonly: o["readonly"] as? Bool ?? false,
                             current: o["current"] as? String ?? "", choices: o["choices"] as? [String] ?? [])
    }

    // MARK: Camera profile (what each model can do, tested the first time it is connected)

    /// Main thread. gphoto2 found a camera: what is known about it, or a test if it is new.
    private func met(_ f: FoundCamera, general: Bool) {
        generic = general
        liveMeasured = false
        noCard = false
        let known = Profiles.load(f.model)
        var p = known ?? CameraProfile(model: f.model, helper: "", connection: "", firstSeen: Date(), lastSeen: Date())
        p.helper = general ? CameraProfile.general : CameraProfile.fastSony
        p.connection = f.connection
        p.lastSeen = Date()
        if known == nil || testing {
            testing = true
            p.liveView = nil
            p.fps = nil
            p.liveViewReason = nil
            message = known == nil ? "Nyt kamera: \(p.shownModel). Tester, hvad det kan…" : "Tester \(p.shownModel) igen…"
        }
        saveProfile(p)
    }

    private func saveProfile(_ p: CameraProfile) {
        profile = p
        Profiles.save(p)
    }

    /// Main thread. Live view works (fps) or not (reason). Saved with the settings found; a test is summed up.
    private func liveViewTested(fps: Double?, reason: String?) {
        guard var p = profile else { return }
        p.liveView = fps == nil ? "none" : "ok"
        p.fps = fps.map { ($0 * 10).rounded() / 10 }
        p.liveViewReason = reason
        p.settings = settings.mapValues { ProfileSetting(current: $0.current, choices: $0.choices, readonly: $0.readonly) }
        p.lastSeen = Date()
        saveProfile(p)
        guard testing else { return }
        testing = false
        let n = Self.editable.filter { p.has($0.name) }.count
        message = "\(p.shownModel) er klar: live view \(p.liveViewText), \(n) af \(Self.editable.count) indstillinger. Klik her for mere."
    }

    /// Main thread. A picture came through, so the shutter works on this camera.
    private func shutterWorked() {
        guard var p = profile, !p.shutterTested else { return }
        p.shutterTested = true
        saveProfile(p)
    }

    /// Starts the connection again and tests the camera as if it were new. The profile is updated.
    func retest() {
        guard !busy, countdown == nil else { return }
        testing = true
        message = "Tester kameraet igen…"
        live.image = nil
        connected = false
        queue.async {
            self.pausedLive = true
            self.stopLive()
            self.found = nil
            self.settingsLoaded = false
            self.pausedLive = false
            self.startLive()
        }
    }

    // MARK: Shutter (a7live takes the picture; live view keeps its connection)

    func trigger(timer: Int) {
        guard !busy, countdown == nil else { return }
        if timer <= 0 { shoot(); return }
        countdown = timer
        timerRun += 1
        tick(timerRun)
    }

    func cancelCountdown() {
        guard countdown != nil else { return }
        countdown = nil
        message = "Timer annulleret"
    }

    private func tick(_ run: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard run == self.timerRun, let c = self.countdown else { return }
            if c <= 1 {
                self.countdown = nil
                self.shoot()
            } else {
                self.countdown = c - 1
                self.tick(run)
            }
        }
    }

    private func shoot() {
        guard !busy else { return }
        busy = true
        newPicture()
        message = "Tager billede…"
        shotNumber += 1
        let number = shotNumber
        // Focus, exposure and the camera's own work; more time for long exposures.
        let exposure = Self.seconds(settings["shutterspeed"]?.current ?? "")
        let wait = 9 + 2 * exposure
        queue.async {
            var sent = false
            if let input = self.helperInput, self.helper?.isRunning == true {
                sent = (try? input.write(contentsOf: Data("SHOOT\n".utf8))) != nil
            }
            if sent { self.shotUntil = Date().addingTimeInterval(exposure + 30) }
            DispatchQueue.main.asyncAfter(deadline: .now() + (sent ? wait : 0)) {
                guard self.busy, self.shotNumber == number else { return }
                self.busy = false
                self.message = sent
                    ? "Der kom ikke noget billede. Kameraet fandt nok ikke fokus. Prøv igen, eller brug manuel fokus."
                    : "Kameraet er ikke klar endnu. Prøv igen om lidt."
            }
        }
    }

    /// Main thread. A picture (or its preview) is here, so the next one can be taken.
    private func shotArrived() {
        shotNumber += 1
        if !changing { busy = false }
    }

    /// "1/125", "13/10", "30" -> seconds. Unknown values ("Bulb") count as 0.
    static func seconds(_ shutter: String) -> Double {
        let p = shutter.split(separator: "/").compactMap { Double($0) }
        return p.count == 2 && p[1] > 0 ? p[0] / p[1] : p.first ?? 0
    }

    // MARK: Looking at pictures

    /// The shot as it is on disk now (its folder may have been renamed), or nil if it is gone.
    func current(_ shot: Shot?) -> Shot? {
        shot.flatMap { s in (PhotoStore.isLook(s.display) ? lookShots : shots).first { $0.id == s.id } }
    }

    func show(_ shot: Shot) {
        if shownShot == nil { Zoom.shared.reset() }  // coming from live view, with its own zoom
        let shot = current(shot) ?? shot
        shownShot = shot
        shownPhoto = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let img = Self.loadImage(shot.display, maxPixels: 2400)
            DispatchQueue.main.async { if self.shownShot?.id == shot.id { self.shownPhoto = img } }
        }
    }

    /// Main thread. Keeps "Seneste billede" on the newest picture in the active folder. Does nothing in live view.
    func refreshLatest() {
        guard prefs.bool(forKey: "showLatest") else { latestPhoto = nil; latestShot = nil; latestLoaded = nil; return }
        guard let newest = shots.first else { latestPhoto = nil; latestShot = nil; latestLoaded = nil; return }
        latestShot = newest
        guard latestLoaded != newest.display else { return }
        latestLoaded = newest.display
        DispatchQueue.global(qos: .userInitiated).async {
            let img = Self.loadImage(newest.display, maxPixels: 2400)
            DispatchQueue.main.async { if self.latestLoaded == newest.display { self.latestPhoto = img } }
        }
    }

    func step(_ delta: Int) {
        let shots = PhotoStore.isLook(shownShot?.display) ? lookShots : shots
        guard let cur = shownShot, let i = shots.firstIndex(where: { $0.id == cur.id }) else {
            if let first = shots.first { show(first) }
            return
        }
        if shots.indices.contains(i + delta) { show(shots[i + delta]) }
    }

    func backToLive() {
        Zoom.shared.reset()
        shownShot = nil
        shownPhoto = nil
    }

    func open(_ shot: Shot) { NSWorkspace.shared.open((current(shot) ?? shot).display) }
    func reveal(_ shot: Shot) { NSWorkspace.shared.activateFileViewerSelecting((current(shot) ?? shot).files) }

    func openFolder() {
        let folder = photoRoot.appendingPathComponent(PhotoStore.shared.activeFolder, isDirectory: true)
        let dir = FileManager.default.fileExists(atPath: folder.path) ? folder : photoRoot
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    /// Stop gphoto2 when the app quits, so it does not keep holding the camera.
    /// Waits for pictures on their way. `then` runs on the main thread.
    func shutdown(then done: @escaping () -> Void) {
        message = "Lukker, når de sidste billeder er hentet…"
        queue.async {
            self.shuttingDown = true
            self.stopLive()
            PhotoStore.shared.finishWork()
            // Not DispatchQueue.main: that stands still while AppKit waits for the answer to "may I quit?".
            RunLoop.main.perform(inModes: [.common, .modalPanel], block: done)
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    // MARK: Helpers

    private func setStatus(_ s: String) {
        DispatchQueue.main.async { self.status = s }
    }

    /// A live view left running by an earlier crash or force quit would block the camera.
    private func killLeftoverLiveView() {
        var killed = false
        for path in [livePath, camlivePath] {
            let k = Process()
            k.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            k.arguments = ["-f", path]
            k.standardOutput = FileHandle.nullDevice
            k.standardError = FileHandle.nullDevice
            try? k.run()
            k.waitUntilExit()
            if k.terminationStatus == 0 { killed = true }
        }
        if killed { usleep(500_000) }
    }

    /// macOS (ptpcamerad) grabs PTP cameras; release it so gphoto2 can claim the USB device.
    private func releaseCamera() {
        let k = Process()
        k.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        k.arguments = ["ptpcamerad", "PTPCamera"]
        k.standardOutput = FileHandle.nullDevice
        k.standardError = FileHandle.nullDevice
        try? k.run()
        k.waitUntilExit()
    }

    /// Runs gphoto2 once, retrying up to 3 times if macOS still holds the camera.
    private func run(_ args: [String], timeout: TimeInterval) -> String {
        var log = ""
        for attempt in 0..<3 {
            if attempt > 0 { usleep(500_000) }
            releaseCamera()
            log = runOnce(args, timeout: timeout)
            if !log.contains("Could not claim") { break }
        }
        return log
    }

    private func runOnce(_ args: [String], timeout: TimeInterval) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: gphoto2Path)
        p.arguments = args
        p.environment = gphoto2Env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return error.localizedDescription }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return String(decoding: data, as: UTF8.self)
    }

    /// Moves the image files of one capture into `dir` under one shared name (prefix + time),
    /// so RAW and JPEG stay together. Never overwrites. Returns the new locations.
    /// `ext` gives a file's real extension (for X.ARW.part: ARW).
    static func moveIn(_ files: [URL], to dir: URL, prefix: String, ext: (URL) -> String = { $0.pathExtension }) -> [URL] {
        let images = files.filter { imageExts.contains(ext($0).lowercased()) }
        guard !images.isEmpty else { return [] }
        let fm = FileManager.default
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let existing = Set(Self.files(in: dir).map { $0.deletingPathExtension().lastPathComponent })
        var base = prefix + stamp.string(from: Date())
        var n = 2
        while existing.contains(base) { base = prefix + stamp.string(from: Date()) + "-\(n)"; n += 1 }
        var saved: [URL] = []
        for (i, f) in images.enumerated() {
            let ext = ext(f).lowercased()
            var target = dir.appendingPathComponent(base + "." + ext)
            if fm.fileExists(atPath: target.path) { target = dir.appendingPathComponent("\(base)-\(i + 1).\(ext)") }
            if (try? fm.moveItem(at: f, to: target)) != nil { saved.append(target) }
        }
        return saved
    }

    static func files(in dir: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                                                      options: [.skipsHiddenFiles])) ?? []
    }

    static func connectionProblem(_ log: String) -> String? {
        if log.contains("No camera found") || log.contains("Could not detect") || log.contains("Unknown model") {
            return "Intet kamera fundet. Tilslut og tænd kameraet (USB-forbindelse: Fjernbetjent pc)."
        }
        if log.contains("Could not claim") { return "macOS holder fast i kameraet. Prøver igen…" }
        return nil
    }

    /// Parses gphoto2 --list-all-config / --get-config output.
    static func parseConfig(_ text: String, fallbackName: String = "") -> [String: CameraSetting] {
        var result: [String: CameraSetting] = [:]
        var path = ""
        var cur: CameraSetting?
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            func value(_ prefix: String) -> String {
                String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            }
            if line.hasPrefix("/") {
                path = line
            } else if line.hasPrefix("Label:") {
                let name = path.isEmpty ? fallbackName : String(path.split(separator: "/").last ?? "")
                cur = CameraSetting(name: name, label: value("Label:"))
            } else if line.hasPrefix("Readonly:") {
                cur?.readonly = value("Readonly:") == "1"
            } else if line.hasPrefix("Current:") {
                cur?.current = value("Current:")
            } else if line.hasPrefix("Choice:") {
                let parts = value("Choice:").split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
                cur?.choices.append(parts.count > 1 ? String(parts[1]) : "")
            } else if line == "END" {
                if let c = cur, !c.name.isEmpty { result[c.name] = c }
                cur = nil
                path = ""
            }
        }
        return result
    }

    static func lastErrorLine(_ log: String) -> String {
        let lines = log.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let line = lines.last { $0.contains("Error") } ?? lines.last ?? "ukendt fejl"
        return String(line.prefix(140))
    }

    /// Small picture for overviews. RAW files carry a ready-made preview, which is many times faster to read.
    static func loadThumb(_ url: URL, maxPixels: Int) -> NSImage? {
        let raw = rawExts.contains(url.pathExtension.lowercased())
        return loadImage(url, maxPixels: maxPixels, useEmbedded: raw)
    }

    static func loadImage(_ url: URL, maxPixels: Int, useEmbedded: Bool = false) -> NSImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            (useEmbedded ? kCGImageSourceCreateThumbnailFromImageIfAbsent : kCGImageSourceCreateThumbnailFromImageAlways): true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

// MARK: - Views

func fittedRect(_ size: CGSize, in box: CGSize) -> CGRect {
    guard size.width > 0, size.height > 0, box.width > 0, box.height > 0 else { return .zero }
    let s = min(box.width / size.width, box.height / size.height)
    let w = size.width * s, h = size.height * s
    return CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
}

func drawGuides(_ ctx: inout GraphicsContext, rect: CGRect, grid: Bool, crop: CropGuide) {
    var area = rect
    if let ratio = crop.ratio, rect.width > 0, rect.height > 0 {
        if ratio < rect.width / rect.height {
            let w = rect.height * ratio
            area = CGRect(x: rect.midX - w / 2, y: rect.minY, width: w, height: rect.height)
        } else {
            let h = rect.width / ratio
            area = CGRect(x: rect.minX, y: rect.midY - h / 2, width: rect.width, height: h)
        }
        var shade = Path(rect)
        shade.addRect(area)
        ctx.fill(shade, with: .color(.black.opacity(0.55)), style: FillStyle(eoFill: true))
        ctx.stroke(Path(area), with: .color(.white.opacity(0.85)), lineWidth: 1)
    }
    if grid {
        var p = Path()
        for i in 1...2 {
            let x = area.minX + area.width * CGFloat(i) / 3
            let y = area.minY + area.height * CGFloat(i) / 3
            p.move(to: CGPoint(x: x, y: area.minY)); p.addLine(to: CGPoint(x: x, y: area.maxY))
            p.move(to: CGPoint(x: area.minX, y: y)); p.addLine(to: CGPoint(x: area.maxX, y: y))
        }
        ctx.stroke(p, with: .color(.white.opacity(0.6)), lineWidth: 1)
    }
}

struct ImageStage: View {
    let image: NSImage
    var rotation = 0  // degrees clockwise: 0, 90 or 270 (live view from a camera held upright)
    let grid: Bool
    let crop: CropGuide

    var body: some View {
        GeometryReader { geo in
            let sideways = rotation == 90 || rotation == 270
            let shown = sideways ? CGSize(width: image.size.height, height: image.size.width) : image.size
            let r = fittedRect(shown, in: geo.size)
            ZStack(alignment: .topLeading) {
                Image(nsImage: image).resizable().interpolation(.medium)
                    .frame(width: sideways ? r.height : r.width, height: sideways ? r.width : r.height)
                    .rotationEffect(.degrees(Double(rotation)))
                    .position(x: r.midX, y: r.midY)
                Canvas { ctx, _ in drawGuides(&ctx, rect: r, grid: grid, crop: crop) }
                    .allowsHitTesting(false)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
    }
}

/// Short Danish names for the camera's English values (gphoto2 itself always gets the original value).
func shownValue(_ v: String) -> String {
    let names = [
        "Auto ISO": "Auto", "f/0": "-", "Automatic": "Auto", "Daylight": "Dagslys", "Shade": "Skygge",
        "Cloudy": "Overskyet", "Tungsten": "Glødelampe", "Fluorescent: Warm White": "Rør varm",
        "Fluorescent: Cold White": "Rør kold", "Fluorescent: Day White": "Rør neutral",
        "Fluorescent: Daylight": "Rør dagslys", "Flash": "Blitz", "Underwater: Auto": "Undervand",
        "Choose Color Temperature": "Kelvin", "Single Shot": "Enkelt",
        "Continuous Low Speed": "Serie langsom", "Burst": "Serie hurtig", "Selftimer 2s": "Selvudløser 2 s",
        "Selftimer 10s": "Selvudløser 10 s", "Preset 1": "Egen 1", "Preset 2": "Egen 2", "Preset 3": "Egen 3",
        // Other brands' texts (camlive passes them through unchanged).
        "Shadow": "Skygge", "AWB White": "Auto hvid", "Fluorescent": "Lysstofrør", "Manual": "Manuel", "Single": "Enkelt",
        "Continuous": "Serie", "Continuous high speed": "Serie hurtig", "Continuous low speed": "Serie langsom",
        "Timer 10 sec": "Selvudløser 10 s", "Timer 2 sec": "Selvudløser 2 s", "Silent single shooting": "Lydløs enkelt",
    ]
    return names[v] ?? v
}

/// A value as shown for one setting: "13/10" as a shutter time is "1,3 s".
func shownSetting(_ name: String, _ v: String) -> String {
    guard name == "shutterspeed" else { return shownValue(v) }
    if v.hasSuffix("/10"), v != "1/10", let n = Double(v.dropLast(3)) {
        return String(format: "%.1f s", n / 10).replacingOccurrences(of: ".", with: ",")
    }
    return Int(v) != nil ? v + " s" : v
}

struct SettingMenu: View {
    @ObservedObject var cam: Camera
    let item: EditableSetting

    var body: some View {
        let s = cam.settings[item.name]
        let why = item.name == "f-number" && s?.current == "f/0" ? "Objektivet kan ikke styres fra kameraet."
            : Limits.locked(item.name, program: cam.settings["expprogram"]?.current ?? "")
        Menu {
            if let s {
                ForEach(Array(cam.menuChoices(item).enumerated()), id: \.offset) { _, c in
                    Button {
                        cam.change(item.name, to: c, title: item.title)
                    } label: {
                        if c == s.current { Label(shownSetting(item.name, c), systemImage: "checkmark") } else { Text(shownSetting(item.name, c)) }
                    }
                }
            }
        } label: {
            Text((item.name == "capturemode" && s != nil ? "" : item.title + ": ") + shownSetting(item.name, s?.current ?? "-"))
        }
        .fixedSize()
        .disabled(s == nil || s?.readonly == true || s?.choices.isEmpty == true || cam.busy || why != nil)
        .help(why ?? item.title)
    }
}

/// One thumbnail. Its own object, so a loaded picture only redraws its own tile.
/// (No @State anywhere: the Command Line Tools have no SwiftUI macro plugin.)
final class Thumb: ObservableObject {
    @Published fileprivate(set) var image: NSImage?
    fileprivate var loading = false
}

/// Keeps the most recently shown thumbnails in memory. Main thread.
final class ThumbStore {
    static let shared = ThumbStore()
    private var thumbs: [URL: Thumb] = [:]
    private var order: [URL] = []
    private let limit = 500
    private let work: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 4
        q.qualityOfService = .userInitiated
        return q
    }()

    func thumb(_ url: URL) -> Thumb {
        if let t = thumbs[url] { return t }
        let t = Thumb()
        thumbs[url] = t
        order.append(url)
        if order.count > limit {
            for old in order.prefix(100) { thumbs[old] = nil }
            order.removeFirst(100)
        }
        return t
    }

    func request(_ url: URL) {
        let t = thumb(url)
        guard t.image == nil, !t.loading else { return }
        t.loading = true
        work.addOperation {
            let img = Camera.loadThumb(url, maxPixels: 600)
            DispatchQueue.main.async {
                t.loading = false
                t.image = img
            }
        }
    }
}

struct ThumbView: View {
    let url: URL
    var height: CGFloat = 163

    var body: some View {
        let thumb = ThumbStore.shared.thumb(url)
        // New identity if the store had dropped this one, so onAppear loads it again.
        ThumbTile(url: url, height: height, thumb: thumb).id(ObjectIdentifier(thumb))
    }
}

private struct ThumbTile: View {
    let url: URL
    let height: CGFloat
    @ObservedObject var thumb: Thumb

    var body: some View {
        Color.gray.opacity(0.25)
            .frame(height: height)
            .overlay { if let image = thumb.image { Image(nsImage: image).resizable().scaledToFit() } }
            .clipped()
            .contentShape(Rectangle())
            .onAppear { ThumbStore.shared.request(url) }
    }
}

/// Asks for a folder name until it is accepted or cancelled.
func askFolderName(_ title: String, button: String, start: String, then use: (String) throws -> Void) {
    var text = start, problem = "Navnet bruges til mappen i Billeder/\(photoRootFolder.lastPathComponent)."
    while true {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = problem
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Annullér")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = text
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        text = field.stringValue
        do { try use(text); return } catch { problem = error.localizedDescription }
    }
}

/// Right side of the camera page: where pictures are saved, and the latest ones, newest first.
struct GalleryView: View {
    @ObservedObject var cam: Camera
    @ObservedObject var store = PhotoStore.shared
    @ObservedObject var page = Page.shared
    @AppStorage("showLatest", store: prefs) private var showLatest = false
    @AppStorage("miniLive", store: prefs) private var miniLive = true
    @AppStorage("rotation", store: prefs) private var rotation = 0
    @AppStorage("grid", store: prefs) private var grid = false
    @AppStorage("crop", store: prefs) private var crop = CropGuide.off.rawValue
    let openLibrary: () -> Void

    var body: some View {
        let looks = store.shots(in: PhotoStore.lookKey(store.activeFolder))
        let onlyLooks = page.sideLooks && !looks.isEmpty
        let shots = onlyLooks ? looks : store.shots(in: store.activeFolder)
        VStack(spacing: 6) {
            Menu {
                Button("Omdøb mappen…") {
                    let old = store.activeFolder
                    askFolderName("Omdøb mappen", button: "Omdøb", start: old) { try store.renameFolder(old, to: $0) }
                }
                Button("Ny mappe…") {
                    askFolderName("Ny mappe til de næste billeder", button: "Opret", start: "") { try store.createFolder($0) }
                }
                Divider()
                Section("Gem i en anden mappe") {
                    ForEach(store.folders) { f in
                        Button { store.setActive(f.name) } label: {
                            if f.name == store.activeFolder { Label(f.name, systemImage: "checkmark") } else { Text(f.name) }
                        }
                    }
                }
            } label: {
                Label(store.activeFolder, systemImage: "folder").lineLimit(1).truncationMode(.middle)
            }
            .help("Mappen, nye billeder gemmes i")
            .padding(.horizontal, 8)
            HStack {
                Text(shots.count == 1 ? "1 billede" : "\(shots.count) billeder")
                    .font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("Se alle billeder", action: openLibrary).controlSize(.small)
            }
            .padding(.horizontal, 8)
            if !looks.isEmpty {
                Picker("Vis", selection: $page.sideLooks) {
                    Text("Billeder").tag(false)
                    Text("Med look (\(looks.count))").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().padding(.horizontal, 8)
            }
            ScrollView {
                VStack(spacing: 8) {
                    if let img = cam.arriving, !onlyLooks {
                        Image(nsImage: img).resizable().scaledToFit()
                            .overlay(alignment: .bottomLeading) { badge("Henter…") }
                    } else if shots.isEmpty {
                        Text("Ingen billeder endnu.\nTryk på mellemrum eller på kameraets udløser.")
                            .multilineTextAlignment(.center)
                            .font(.caption).foregroundColor(.secondary).padding(.top, 20)
                    }
                    LazyVStack(spacing: 8) {
                        ForEach(shots) { shot in tile(shot) }
                    }
                }
                .padding(6)
            }
            // Not needed while the large live view is on screen.
            if showLatest || cam.shownShot != nil { mini }
        }
        .padding(.top, 8)
    }

    private var mini: some View {
        VStack(spacing: 4) {
            Divider()
            HStack {
                Text("Live view").font(.caption).foregroundColor(.secondary)
                Spacer()
                Toggle("Vis lille live view", isOn: $miniLive).toggleStyle(.switch).controlSize(.mini).labelsHidden()
                    .help("Slå det lille live view til eller fra")
            }
            .padding(.horizontal, 8)
            if miniLive {
                ZStack {
                    Color.black
                    if cam.connected {
                        LiveStage(live: cam.live, rotation: rotation, grid: grid, crop: CropGuide(rawValue: crop) ?? .off)
                    } else {
                        Text("Ikke forbundet").font(.caption).foregroundColor(.gray)
                    }
                }
                .frame(height: rotation == 0 ? 130 : 220)
                .clipped()
                .contentShape(Rectangle())
                .onTapGesture { showLatest = false; cam.backToLive() }
                .help("Klik for stort live view")
                .padding(.horizontal, 6)
            }
        }
        .padding(.bottom, 8)
    }

    private func badge(_ text: String) -> some View {
        Text(text).font(.system(size: 9, weight: .semibold)).padding(3)
            .background(Color.black.opacity(0.6)).foregroundColor(.white)
    }

    private func tile(_ shot: Shot) -> some View {
        ThumbView(url: shot.display, height: 150)
            .overlay(alignment: .bottomLeading) { if shot.hasRaw { badge(shot.hasJpeg ? "RAW+JPG" : "RAW") } }
            .overlay(alignment: .topTrailing) {
                if store.picked.contains(shot.display) {
                    Image(systemName: "star.fill").foregroundColor(.yellow).shadow(radius: 2).padding(5)
                }
            }
            .overlay(Rectangle().stroke(cam.shownShot?.id == shot.id ? Color.accentColor : Color.clear, lineWidth: 3))
            .onTapGesture { cam.show(shot) }
            .help(shot.id)
            .contextMenu {
                let on = store.picked.contains(shot.display)
                Button(on ? "Fjern stjerne" : "Stjernemarkér") { store.setPicked([shot], !on) }
                Button("Åbn i Preview") { cam.open(shot) }
                Button("Vis i Finder") { cam.reveal(shot) }
            }
    }
}

/// The newest picture, large. A picture on its way is shown as soon as its preview is here.
struct LatestStage: View {
    @ObservedObject var cam: Camera
    let grid: Bool
    let crop: CropGuide

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let img = cam.arriving ?? cam.latestPhoto {
                ZoomStage(image: img, url: cam.arriving == nil ? cam.latestShot?.display : nil, grid: grid, crop: crop)
                Text(cam.arriving != nil ? "Henter…" : cam.latestShot?.id ?? "")
                    .font(.callout).foregroundColor(.white).padding(6)
                    .background(Color.black.opacity(0.6)).padding(8)
            } else {
                Text(cam.latestShot == nil ? "Ingen billeder i mappen endnu" : "Åbner billedet…")
                    .foregroundColor(.gray).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { cam.refreshLatest() }
        // The value is published just before it changes, so look one turn later.
        .onReceive(PhotoStore.shared.$shotsByFolder) { _ in DispatchQueue.main.async { cam.refreshLatest() } }
        .onReceive(PhotoStore.shared.$activeFolder) { _ in DispatchQueue.main.async { cam.refreshLatest() } }
    }
}

/// Which page the window shows.
final class Page: ObservableObject {
    static let shared = Page()
    @Published var library = false
    /// The side of the camera page shows the copies with a look instead of the pictures.
    @Published var sideLooks = false
    /// The "Kamera" sheet: what the camera can do.
    @Published var cameraSheet = false
}

struct RootView: View {
    @ObservedObject var page = Page.shared

    var body: some View {
        VStack(spacing: 0) {
            UpdateBanner()  // UpdateCheck.swift
            if page.library { LibraryView(close: { page.library = false }) } else { ContentView() }
        }
        .frame(minWidth: 1220, minHeight: 660)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

extension NSImage {
    /// Turned 90 or 270 degrees clockwise.
    func turned(_ degrees: Int) -> NSImage {
        guard degrees == 90 || degrees == 270, let cg = cgImage(forProposedRect: nil, context: nil, hints: nil),
              let ctx = CGContext(data: nil, width: cg.height, height: cg.width, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return self }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        if degrees == 90 { ctx.translateBy(x: 0, y: w); ctx.rotate(by: -.pi / 2) }
        else { ctx.translateBy(x: h, y: 0); ctx.rotate(by: .pi / 2) }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage().map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) } ?? self
    }
}

/// The large live view, with zoom.
struct LiveZoomStage: View {
    @ObservedObject var live: LiveFrame
    let rotation: Int
    let grid: Bool
    let crop: CropGuide
    var ghost = false  // only the camera page shows the ghost overlay

    var body: some View {
        if let f = live.image { ZoomStage(image: f.turned(rotation), url: nil, live: true, grid: grid, crop: crop, ghost: ghost ? rotation : nil) }
    }
}

/// Only this view redraws for every live view picture.
struct LiveStage: View {
    @ObservedObject var live: LiveFrame
    let rotation: Int
    let grid: Bool
    let crop: CropGuide

    var body: some View {
        if let f = live.image { ImageStage(image: f, rotation: rotation, grid: grid, crop: crop) }
    }
}

struct StarButton: View {
    let cam: Camera
    let shot: Shot
    @ObservedObject private var store = PhotoStore.shared

    init(cam: Camera, shot: Shot) {
        self.cam = cam
        self.shot = shot
    }

    var body: some View {
        let now = cam.current(shot) ?? shot
        let on = store.picked.contains(now.display)
        Button { store.setPicked([now], !on) } label: {
            Label(on ? "Stjernemarkeret" : "Stjernemarkér", systemImage: on ? "star.fill" : "star")
                .foregroundColor(on ? .yellow : .white)
        }
        .keyboardShortcut("u", modifiers: [])
        .help(on ? "Fjern stjerne (U)" : "Stjernemarkér (U)")
    }
}

struct ContentView: View {
    @ObservedObject var cam = Camera.shared
    @ObservedObject var page = Page.shared
    @AppStorage("grid", store: prefs) private var grid = false
    @AppStorage("crop", store: prefs) private var crop = CropGuide.off.rawValue
    @AppStorage("timer", store: prefs) private var timer = 0
    @AppStorage("showLatest", store: prefs) private var showLatest = false
    @AppStorage("gallery", store: prefs) private var gallery = true
    @AppStorage("rotation", store: prefs) private var rotation = 0

    private var guide: CropGuide { CropGuide(rawValue: crop) ?? .off }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                topBar
                Divider()
                stage
                LookStrip()
                Divider()
                bottomBar
            }
            if gallery {
                Divider()
                GalleryView(cam: cam, openLibrary: { cam.cancelCountdown(); cam.backToLive(); Page.shared.library = true }).frame(width: 240)
            }
        }
        .onReceive(PhotoStore.shared.$problem) { text in
            guard let text else { return }
            DispatchQueue.main.async { cam.message = text }
        }
        .sheet(isPresented: $page.cameraSheet) { CameraSheet(cam: cam) }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            ForEach(Camera.editable) { SettingMenu(cam: cam, item: $0) }
            Spacer()
            LooksButton()
            ClientButton()
            Toggle(isOn: $grid) { Image(systemName: "grid") }.toggleStyle(.button).help("Gitter i tredjedele")
            Menu {
                Picker("Drej live view", selection: $rotation) {
                    Text("Vandret").tag(0)
                    Text("Lodret ↻").tag(90)
                    Text("Lodret ↺").tag(270)
                }
                .pickerStyle(.inline)
                Picker("Beskæring", selection: $crop) {
                    ForEach(CropGuide.allCases) { Text($0.rawValue).tag($0.rawValue) }
                }
                .pickerStyle(.inline)
                Divider()
                GhostMenu()
                Divider()
                PeakMenu()
            } label: { Text("Visning") }
            .fixedSize()
            .background(GhostKey())
            .help("Drej live view, vis hvor billedet beskæres, spøgelsesbillede og fokus-peaking")
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private var stage: some View {
        ZStack {
            Color.black
            if let shot = cam.shownShot {
                if let photo = cam.shownPhoto {
                    ZoomStage(image: photo, url: shot.display, grid: grid, crop: guide)
                } else {
                    ProgressView().controlSize(.large)
                }
                photoBar(shot)
            } else if showLatest {
                LatestStage(cam: cam, grid: grid, crop: guide)
            } else if cam.connected && cam.frame != nil {
                LiveZoomStage(live: cam.live, rotation: rotation, grid: grid, crop: guide, ghost: true)
                    .overlay(alignment: .topLeading) { GhostControls() }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "camera").font(.system(size: 40))
                    Text(cam.status).multilineTextAlignment(.center)
                }
                .foregroundColor(.gray).padding()
            }
            if let c = cam.countdown {
                Text("\(c)").font(.system(size: 140, weight: .bold)).foregroundColor(.white).shadow(radius: 10)
            }
        }
        .clipped()
    }

    private func photoBar(_ shot: Shot) -> some View {
        VStack {
            HStack(spacing: 8) {
                Button { cam.step(-1) } label: { Image(systemName: "chevron.left") }
                    .keyboardShortcut(.leftArrow, modifiers: []).help("Nyere billede (←)")
                Button { cam.step(1) } label: { Image(systemName: "chevron.right") }
                    .keyboardShortcut(.rightArrow, modifiers: []).help("Ældre billede (→)")
                Text(shot.id + (shot.hasRaw && shot.hasJpeg ? "  ·  RAW+JPG" : ""))
                    .font(.callout).foregroundColor(.white)
                Spacer()
                StarButton(cam: cam, shot: shot)
                GhostPinButton(url: (cam.current(shot) ?? shot).display)
                Button("Åbn i Preview") { cam.open(shot) }
                Button("Vis i Finder") { cam.reveal(shot) }
                Button(showLatest ? "Tilbage til seneste" : "Tilbage til live view") { cam.backToLive() }
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(8)
            .background(Color.black.opacity(0.6))
            .environment(\.colorScheme, .dark)
            Spacer()
        }
    }

    /// Short on purpose: the full guidance is shown in the middle of the window.
    private var statusLine: String {
        // The camera's name says it is connected; clicking it opens the "Kamera" sheet.
        var parts = [cam.connected ? cam.profile?.shownModel ?? "Forbundet" : "Ikke forbundet"]
        if let p = cam.settings["expprogram"]?.current, !p.isEmpty { parts.append("Program \(p)") }
        if let b = cam.settings["batterylevel"]?.current, !b.isEmpty { parts.append("Batteri \(b)") }
        return parts.joined(separator: " · ")
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Circle().fill(cam.connected ? Color.green : Color.red).frame(width: 10, height: 10)
            Button { cam.cutOffSeen(); page.cameraSheet = true } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusLine).font(.callout)
                    if !cam.message.isEmpty {
                        Text(cam.message).font(.caption).foregroundColor(.secondary)
                    }
                }
                .lineLimit(1).truncationMode(.middle)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Klik for at se, hvad kameraet kan")
            Spacer()
            if !gallery, let t = cam.lastThumb, let s = cam.current(cam.lastShot) {
                Button { cam.show(s) } label: {
                    Image(nsImage: t).resizable().aspectRatio(contentMode: .fit).frame(height: 40)
                }
                .buttonStyle(.plain).help("Vis sidste billede")
            }
            Picker("Timer", selection: $timer) {
                Text("Ingen timer").tag(0)
                Text("Timer 3 sek.").tag(3)
                Text("Timer 10 sek.").tag(10)
            }
            .labelsHidden().fixedSize()
            Picker("Stort billede", selection: Binding(get: { showLatest }, set: { showLatest = $0; cam.backToLive() })) {
                Text("Live view").tag(false)
                Text("Seneste billede").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .help("Skift med L")
            .background(Button("") { showLatest.toggle(); cam.backToLive() }
                .keyboardShortcut("l", modifiers: []).opacity(0).accessibilityHidden(true))
            Toggle(isOn: $gallery) { Image(systemName: "sidebar.right") }.toggleStyle(.button)
                .help("Vis eller skjul billederne i siden")
            Button("Åbn mappe") { cam.openFolder() }
            if cam.countdown != nil {
                Button("Annullér") { cam.cancelCountdown() }
                    .keyboardShortcut(.space, modifiers: []).controlSize(.large)
            } else {
                Button { cam.trigger(timer: timer) } label: {
                    Text(cam.busy ? "Arbejder…" : "Tag billede").frame(minWidth: 110)
                }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(cam.busy)
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(10)
    }
}

// MARK: - Self-test (developer only)
// A7TETHER_SELFTEST=camera   runs every feature against the fake camera (dev/fake-*)
// A7TETHER_SELFTEST=nocamera checks the "no camera" state (with FAKE_NO_CAMERA=1)
// A7TETHER_SELFTEST=generic  another brand on camlive (dev/fake-camlive.py, FAKE_MODEL=Canon EOS 5D Mark IV)
// A7TETHER_SELFTEST=real     live view, ISO change and back, and 2 pictures with the real camera
// A7TETHER_SNAPSHOT=<file.png> also renders the window to a PNG. The app quits when done.

enum SelfTest {
    static func run(_ cam: Camera, mode: String) {
        DispatchQueue.global().async {
            var failures = 0
            func log(_ s: String) { print("SELFTEST " + s); fflush(stdout) }
            func check(_ ok: Bool, _ what: String) {
                log((ok ? "PASS " : "FAIL ") + what)
                if !ok { failures += 1 }
            }
            func onMain<T>(_ f: () -> T) -> T { DispatchQueue.main.sync(execute: f) }
            func wait(_ seconds: Double, _ cond: () -> Bool) -> Bool {
                let end = Date().addingTimeInterval(seconds)
                while Date() < end {
                    if onMain(cond) { return true }
                    usleep(100_000)
                }
                return false
            }
            func windowPicture(_ path: String) {
                guard let v = NSApp.windows.first(where: { $0.isVisible })?.contentView,
                      let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            func liveResumes() -> Bool {
                let n = onMain { cam.framesShown }
                return wait(15) { cam.framesShown > n + 3 }
            }

            if env["A7TETHER_LATEST"] != nil { onMain { prefs.set(true, forKey: "showLatest") } }
            if ["snapshot", "zoom", "looks", "client", "ghost", "peaking", "update"].contains(mode) {
                check(wait(20) { cam.frame != nil }, "live view shows a frame")
            } else if mode == "real" {
                check(wait(40) { cam.frame != nil }, "live view shows a frame (\(onMain { cam.status }))")
                check(liveResumes(), "live view keeps updating")
                for n in Camera.editable.map(\.name) + ["expprogram", "batterylevel"] {
                    let s = onMain { cam.settings[n] }
                    check(s != nil, "\(n) = \(s?.current ?? "-"), \(s?.choices.count ?? 0) choices, readonly \(s?.readonly ?? true)")
                }
                if let iso = onMain({ cam.settings["iso"] }), !iso.current.isEmpty {
                    for v in [iso.current == "400" ? "800" : "400", iso.current] {
                        onMain { cam.change("iso", to: v, title: "ISO") }
                        check(wait(40) { !cam.busy } && onMain { cam.settings["iso"]?.current } == v, "ISO set to \(v)")
                        check(liveResumes(), "live view back after ISO change")
                    }
                }
                for i in 1...3 {
                    let t = Date(), before = onMain { cam.shots.count }
                    onMain { prefs.set(i == 3, forKey: "showLatest") }
                    onMain { cam.trigger(timer: 0) }
                    func since() -> String { String(format: "%.1f s", Date().timeIntervalSince(t)) }
                    let seen = wait(20) { cam.arriving != nil || cam.shots.count > before }  // a JPEG has no preview
                    check(seen, "picture \(i): on screen after \(since())")
                    check(wait(20) { cam.shots.count > before && cam.arriving == nil }, "picture \(i): saved after \(since()) (\(onMain { cam.message }))")
                    check(liveResumes(), "live view back after \(since())")
                }
                check(wait(15) { cam.latestPhoto != nil && cam.latestShot?.id == cam.shots.first?.id }, "newest picture shown large")
                let stops = onMain { cam.settings["f-number"]?.choices ?? [] }
                check(onMain { cam.lens != nil }, "lens known: \(onMain { cam.lens?.name ?? "-" }), menu \(stops.first ?? "") to \(stops.last ?? "")")
                let t0 = Date(), shutter = onMain { cam.settings["shutterspeed"]?.current ?? "" }
                for v in ["1/500", shutter] {
                    onMain { cam.change("shutterspeed", to: v, title: "Tid") }
                    check(wait(30) { !cam.busy } && onMain { cam.settings["shutterspeed"]?.current } == v, "shutter set to \(v)")
                }
                log("two shutter changes took \(String(format: "%.1f", Date().timeIntervalSince(t0))) s")
            } else if mode == "nocamera" {
                check(wait(15) { cam.status.contains("Intet kamera") }, "no camera: status says so (\(onMain { cam.status }))")
                check(onMain { cam.frame == nil && cam.settings.isEmpty }, "no camera: no frame, settings empty")
                check(wait(5) { !PhotoStore.shared.folders.isEmpty }, "no camera: folders still listed")
                // From A7 Tether to Open Tether: old choices copied once, old folders kept (temporary folders and domains only).
                RenameSelfTest.run(check)
                check(wait(5) { NSApp.windows.contains { $0.isVisible && $0.title == appName } }, "window title is \(appName) (\(onMain { NSApp.windows.map(\.title) }))")
                check(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String == appName && Bundle.main.bundleIdentifier == "io.github.jcskoedt.opentether", "app name and id in Info.plist")
                // The whole window with its title bar, to see the name: <snapshot>-titel.png.
                if let path = env["A7TETHER_SNAPSHOT"]?.replacingOccurrences(of: ".png", with: "-titel.png") {
                    onMain {
                        guard let frame = NSApp.windows.first(where: { $0.isVisible })?.contentView?.superview,
                              let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
                        frame.cacheDisplay(in: frame.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                }
            } else if mode == "reconnect" {
                ReconnectSelfTest.run(cam, check: check)
            } else if mode == "generic" {
                let model = env["FAKE_MODEL"] ?? "Canon EOS 5D Mark IV"
                check(wait(20) { cam.message.hasPrefix("Nyt kamera: \(model)") }, "new camera announced (\(onMain { cam.message }))")
                check(wait(20) { cam.frame != nil }, "live view shows a frame")
                check(onMain { cam.generic && cam.profile?.helper == CameraProfile.general }, "\(model) uses camlive")
                check(wait(10) { cam.profile?.liveView == "ok" && (cam.profile?.fps ?? 0) > 5 },
                      "live view tested: \(onMain { cam.profile?.liveViewText ?? "-" })")
                check(wait(5) { cam.message.contains("er klar") }, "summary shown (\(onMain { cam.message }))")
                let menu = { (name: String) in onMain { cam.menuChoices(Camera.editable.first { $0.name == name }!) } }
                let iso = menu("iso")
                check(iso.first == "Auto" && iso.last == "12800" && iso.count == 9, "ISO menu is the camera's own (\(iso.joined(separator: " ")))")
                check(menu("shutterspeed").first == "30" && menu("shutterspeed").last == "1/4000", "shutter menu 30 to 1/4000")
                check(menu("f-number").first == "f/4" && menu("f-number").last == "f/22", "aperture menu f/4 to f/22")
                let drive = menu("capturemode")
                check(drive.count == 6 && drive == onMain { cam.settings["capturemode"]?.choices ?? [] }, "drive menu shows all the camera's choices (\(drive.count))")
                check(onMain { cam.settings["expprogram"]?.current == "M" && Limits.locked("shutterspeed", program: "M") == nil }, "mode dial read (M), menus open")
                check(Limits.locked("shutterspeed", program: "A") != nil, "mode dial A locks the shutter menu")
                onMain { cam.change("iso", to: "800", title: "ISO") }
                check(wait(20) { !cam.busy } && onMain { cam.settings["iso"]?.current } == "800", "SET iso 800 round-trips (\(onMain { cam.message }))")
                onMain { cam.change("whitebalance", to: "Shadow", title: "Hvidbal.") }
                check(wait(20) { !cam.busy } && onMain { cam.settings["whitebalance"]?.current } == "Shadow", "SET with the camera's own text (Shadow)")
                check(liveResumes(), "live view goes on after a change")
                let before = onMain { cam.shots.count }
                onMain { cam.trigger(timer: 0) }
                check(wait(20) { cam.shots.count == before + 1 && cam.lastShot?.files.count == 2 },
                      "CR2+JPG saved as one shot (\(onMain { cam.lastShot?.files.map(\.lastPathComponent).joined(separator: " ") ?? cam.message }))")
                check(wait(5) { cam.profile?.shutterTested == true }, "shutter marked as working")
                let table = "Model                          Port\n----------------------------------------------------------\n"
                let detected = { (rows: [String]) in FoundCamera(autoDetect: table + rows.joined(separator: "\n"))?.model ?? "-" }
                check(detected(["Apple iPhone 5 (PTP mode)      usb:020,004", "Canon EOS R6                   usb:020,007"]) == "Canon EOS R6",
                      "auto-detect skips an iPhone listed first")
                check(detected(["Canon EOS R6                   usb:020,007", "Sony Alpha-A7 II (Control)     usb:020,008"]) == "Sony Alpha-A7 II (Control)",
                      "auto-detect prefers the A7 II")
                check(detected(["Apple iPad                     usb:020,004"]) == "-", "auto-detect: a phone alone is no camera")
                let state = URL(fileURLWithPath: env["A7TETHER_CAMLIVE"] ?? "/").deletingLastPathComponent().appendingPathComponent("fake-state")
                try? FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: state.appendingPathComponent("nofocus").path, contents: nil)
                onMain { cam.trigger(timer: 0) }
                check(wait(3) { !cam.busy && cam.message.contains("fokus") }, "NOFOCUS ends the shot at once (\(onMain { cam.message }))")
                usleep(10_000_000)  // past the shot's time-out (9 s + 2 x 1/125)
                check(onMain { cam.message.contains("fokus") && !cam.busy }, "NOFOCUS message is not replaced by the time-out (\(onMain { cam.message }))")
                let beforeNoCard = onMain { cam.shots.count }
                FileManager.default.createFile(atPath: state.appendingPathComponent("nocard").path, contents: nil)
                onMain { cam.trigger(timer: 0) }
                check(wait(3) { !cam.busy && cam.message.contains("hukommelseskort") }, "camlive Error during a shot ends it and is shown (\(onMain { cam.message }))")
                check(wait(20) { cam.shots.count == beforeNoCard + 1 && cam.message.contains("er gemt") && cam.message.contains("kun på Mac'en") },
                      "picture without a memory card is saved, and the message says it is only on the Mac (\(onMain { cam.message }))")
                let disk = Profiles.load(model)
                check(disk?.shutterTested == true && disk?.helper == CameraProfile.general && disk?.liveView == "ok"
                      && disk?.settings["iso"]?.choices.count == 9, "profile file written (\(Profiles.file(model).lastPathComponent))")
                onMain { Page.shared.cameraSheet = true }
                check(wait(5) { NSApp.windows.contains { $0.isSheet && $0.isVisible } }, "camera sheet opens")
                if let path = env["A7TETHER_SNAPSHOT"]?.replacingOccurrences(of: ".png", with: "-kamera.png") {
                    usleep(500_000)
                    let ok: Bool = onMain {
                        MainActor.assumeIsolated {
                            let r = ImageRenderer(content: CameraSheet(cam: cam).background(Color(nsColor: .windowBackgroundColor)))
                            r.scale = 1
                            guard let tiff = r.nsImage?.tiffRepresentation,
                                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
                            else { return false }
                            return (try? png.write(to: URL(fileURLWithPath: path))) != nil
                        }
                    }
                    check(ok, "camera sheet rendered to \(path)")
                }
                onMain { Page.shared.cameraSheet = false }
                let first = disk?.firstSeen
                onMain { cam.retest() }
                check(wait(30) { cam.message.contains("er klar") && cam.frame != nil }, "test again: live view and summary back (\(onMain { cam.message }))")
                check(onMain { cam.profile?.firstSeen == first && cam.profile?.shutterTested == true }, "test again keeps first seen and the shutter result")
            } else {
                check(wait(20) { cam.frame != nil }, "live view shows a frame")
                check(liveResumes(), "live view keeps updating")
                check(onMain { cam.settings["iso"]?.current } == "400", "settings read (ISO 400)")
                check(onMain { cam.settings["shutterspeed"]?.choices.count ?? 0 } > 5, "shutter speed choices read")
                check(onMain { cam.settings["batterylevel"]?.current } == "80%", "battery read")
                check(onMain { cam.settings["expprogram"]?.current } == "M", "exposure program read")

                onMain { cam.change("iso", to: "800", title: "ISO") }
                check(wait(20) { !cam.busy } && onMain { cam.settings["iso"]?.current } == "800",
                      "ISO changed to 800 (\(onMain { cam.message }))")
                check(liveResumes(), "live view back after changing a setting")

                check(liveResumes() && onMain { cam.settings["iso"]?.choices.last } == "25600", "ISO menu stops where the camera does")
                onMain { cam.change("f-number", to: "f/1.4", title: "Blænde") }
                check(wait(20) { !cam.busy } && onMain { cam.settings["f-number"]?.current == "f/2.8" && cam.message.contains("så åben") },
                      "aperture stops at the lens (\(onMain { cam.message }))")
                onMain { cam.change("shutterspeed", to: "1/500", title: "Tid") }
                check(wait(20) { !cam.busy } && onMain { cam.settings["shutterspeed"]?.current } == "1/500", "shutter changed")
                check(Limits.locked("shutterspeed", program: "A") != nil && Limits.locked("f-number", program: "A") == nil
                      && Limits.locked("iso", program: "M") == nil, "menus follow the mode dial")
                check(wait(5) { cam.shots.count == 1 }, "picture left by a cut-off session is kept")
                let before = onMain { cam.shots.count }
                onMain { prefs.set(true, forKey: "showLatest"); cam.trigger(timer: 0) }
                check(wait(10) { cam.arriving != nil && !cam.busy }, "preview shown before the picture is saved")
                check(wait(15) { cam.shots.count == before + 1 && cam.lastShot?.files.count == 2 },
                      "RAW+JPG saved as one shot (\(onMain { cam.message }))")
                check(wait(5) { cam.arriving == nil }, "preview replaced by the real picture")
                check(wait(10) { cam.latestPhoto != nil && cam.latestShot?.id == cam.lastShot?.id }, "'Seneste billede' shows the new shot")
                check(liveResumes(), "live view goes on after a picture")

                onMain { cam.trigger(timer: 2) }
                check(onMain { cam.countdown } == 2, "self-timer starts at 2")
                check(wait(30) { cam.countdown == nil && cam.shots.count == before + 2 }, "self-timer capture saved")
                check(wait(10) { cam.latestShot?.id == cam.shots.first?.id && cam.latestPhoto != nil }, "'Seneste billede' follows the next shot")
                onMain { prefs.set(false, forKey: "showLatest") }
                onMain { cam.trigger(timer: 10) }
                usleep(1_200_000)
                onMain { cam.cancelCountdown() }
                usleep(10_000_000)
                check(onMain { cam.shots.count } == before + 2, "cancelled timer takes no picture")

                onMain { cam.show(cam.shots[0]); cam.step(1) }
                check(onMain { cam.shownShot?.id == cam.shots[1].id }, "→ goes to the older shot")
                check(wait(10) { cam.shownPhoto != nil }, "large photo loaded")
                onMain { cam.step(-1) }
                check(onMain { cam.shownShot?.id == cam.shots[0].id }, "← goes back to the newer shot")
                onMain { cam.backToLive() }

                onMain { cam.change("capturemode", to: "Continuous Low Speed", title: "Optagelse") }
                check(wait(20) { !cam.busy } && onMain { cam.settings["capturemode"]?.current } == "Continuous Low Speed", "drive mode set to series")
                check(liveResumes(), "live view back after drive mode")
                onMain { cam.trigger(timer: 0) }
                check(wait(20) { cam.shots.count == before + 5 }, "series gives 3 shots (\(onMain { cam.shots.count - before - 2 }))")
                onMain { cam.change("capturemode", to: "Single Shot", title: "Optagelse") }
                check(wait(20) { !cam.busy } && liveResumes(), "drive mode back to single")

                let store = PhotoStore.shared
                let old = onMain { store.activeFolder }
                let star = onMain { cam.shots[0] }
                let copies = star.display.deletingLastPathComponent().appendingPathComponent("Stjernemarkerede", isDirectory: true)
                func copied() -> Int { Camera.files(in: copies).count }
                let total = onMain { cam.shots.count }
                onMain { store.setPicked([star], true) }
                check(wait(5) { copied() == star.files.count }, "starred picture is copied to Stjernemarkerede (\(copied()) files)")
                check(star.files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }, "the original stays")
                onMain { store.reload() }
                usleep(500_000)
                check(onMain { cam.shots.count == total && !store.folders.contains { $0.name == "Stjernemarkerede" } }, "copies are not counted as pictures")
                onMain { cam.trigger(timer: 0) }  // rename while a picture is on its way
                check(onMain { (try? store.renameFolder(old, to: "Test Å mappe")) != nil }, "folder renamed")
                check(wait(20) { store.activeFolder == "Test Å mappe" && cam.shots.count == before + 6 },
                      "picture taken during the rename lands in the renamed folder (\(onMain { cam.message }))")
                if let fake = env["A7TETHER_GPHOTO2"] {
                    let flag = URL(fileURLWithPath: fake).deletingLastPathComponent().appendingPathComponent("fake-state/press")
                    FileManager.default.createFile(atPath: flag.path, contents: nil)
                    check(wait(10) { cam.shots.count == before + 7 }, "camera's own button: picture fetched")
                }
                onMain { _ = try? store.createFolder("Anden mappe") }
                onMain { cam.trigger(timer: 0) }
                check(wait(20) { store.shots(in: "Anden mappe").count == 1 && store.shots(in: "Test Å mappe").count == before + 7 },
                      "new folder receives the next picture")

                if let first = onMain({ cam.shots.first }) {
                    onMain { ThumbStore.shared.request(first.display) }
                    check(wait(10) { ThumbStore.shared.thumb(first.display).image != nil }, "thumbnail loads")
                }
                check(onMain { !cam.generic && cam.profile?.helper == CameraProfile.fastSony && cam.profile?.liveView == "ok" },
                      "A7 II uses a7live (\(onMain { cam.profile?.shownModel ?? "-" }), live view \(onMain { cam.profile?.liveViewText ?? "-" }))")
                check(onMain { cam.menuChoices(Camera.editable[5]) } == ["Single Shot", "Continuous Low Speed", "Burst"], "A7 II drive menu as before")
                let a7 = onMain { cam.profile?.model ?? "" }
                check(Profiles.load(a7)?.shutterTested == true && Profiles.load(a7)?.helper == CameraProfile.fastSony, "A7 II profile saved")
            }

            if mode == "client" { ClientSelfTest.run(cam, check: check, wait: wait) }  // ClientSelfTest.swift
            if env["A7TETHER_PAGE"] == "library" { onMain { Page.shared.library = true } }
            // LooksSelfTest checks .cube files and the LUT folder (A7TETHER_LUTDIR). False: no looks to test further.
            if mode == "looks", LooksSelfTest.run(check: check) {
                let looks = Looks.shared
                // For comparison with an independent calculation: every look at full strength, and one at 60 %.
                if let dir = env["A7TETHER_LOOKOUT"], let src = NSImage(contentsOfFile: dir + "/in.png")?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    for look in looks.all {
                        let out = onMain { looks.render(src, look: look, strength: look.key == "kongens_land" ? 0.6 : 1) }
                        try? NSBitmapImageRep(cgImage: out).representation(using: .png, properties: [:])?
                            .write(to: URL(fileURLWithPath: "\(dir)/\(look.group)-\(look.key).png"))
                    }
                }
                check(wait(20) { cam.shots.count >= 1 }, "a picture to look at")
                onMain { looks.open = true; cam.show(cam.shots[0]) }
                check(wait(10) { cam.shownPhoto != nil && looks.sample != nil }, "samples made from the picture on screen")
                let wanted = env["A7TETHER_LOOK"] ?? "tmls_kodak_clean"
                onMain { looks.current = looks.all.first { $0.key == wanted } ?? looks.all.first { $0.key.hasPrefix(wanted) } ?? looks.all.first }
                onMain { Zoom.shared.toggle() }
                check(wait(15) { Zoom.shared.view?.fullLoaded == true }, "look on while zoomed, all pixels loaded")
                if let full = onMain({ Camera.loadImage(cam.shots[0].display, maxPixels: 20_000)?.cgImage(forProposedRect: nil, context: nil, hints: nil) }) {
                    let t = Date()
                    _ = onMain { looks.applied(to: full) }
                    let s = Date().timeIntervalSince(t)
                    check(s < 0.5, "look on \(full.width) x \(full.height) pixels takes \(String(format: "%.2f", s)) s")
                }
                onMain { Zoom.shared.toggle() }
                usleep(300_000)
                let file = onMain { cam.shots[0].display }
                let before = try? Data(contentsOf: file)
                check(onMain { Zoom.shared.file == file }, "the file on screen is known")
                onMain { looks.save(file) }
                check(wait(30) { looks.saved != nil }, "saved with look (\(onMain { looks.saved?.lastPathComponent ?? looks.problem ?? "-" }))")
                check((try? Data(contentsOf: file)) == before, "the original is unchanged")
                let total = onMain { cam.shots.count }
                check(wait(5) { cam.lookShots.count >= 1 }, "copy with look listed in the app")
                onMain { Page.shared.sideLooks = true; cam.show(cam.lookShots[0]) }
                check(wait(10) { cam.shownPhoto != nil && PhotoStore.isLook(Zoom.shared.file) }, "copy opens large")
                check(onMain { cam.shots.count == total && !cam.shots.contains { PhotoStore.isLook($0.display) } }, "originals are listed as before")
                onMain { looks.save(file) }
                check(wait(30) { looks.saved?.lastPathComponent.contains("(2)") == true }, "saving again does not overwrite")
            }
            if mode == "zoom" {
                // Z works on the stage the user sees: wait until the live stage is there (as for the picture below).
                check(wait(10) { cam.connected && Zoom.shared.view != nil && Zoom.shared.file == nil }, "live view stage shown")
                onMain { Zoom.shared.toggle() }
                check(wait(5) { abs(Zoom.shared.scale - 3) < 0.01 }, "live view zooms to 3 times")
                onMain { Zoom.shared.view?.zoom(by: 1.2, at: nil) }
                check(liveResumes() && onMain { abs(Zoom.shared.scale - 3.6) < 0.01 }, "zoom holds while live view runs (\(onMain { Zoom.shared.scale }))")
                if let path = env["A7TETHER_LIVESHOT"] { onMain { windowPicture(path) } }
                // Needs A7TETHER_ROOT with at least two large (camera size) pictures in today's folder, next to each other.
                // Smaller pictures left there by other runs (ghost, looks, client) are skipped.
                func large(_ s: Shot) -> Bool {
                    guard let src = CGImageSourceCreateWithURL(s.display as CFURL, nil),
                          let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return false }
                    return (p[kCGImagePropertyPixelWidth] as? Int ?? 0) >= 4000
                }
                check(wait(20) { cam.shots.filter(large).count >= 2 }, "two pictures to look at")
                onMain { cam.show(cam.shots.first(where: large)!) }
                check(wait(10) { cam.shownPhoto != nil && Zoom.shared.view != nil }, "large picture shown")
                usleep(700_000)
                check(onMain { !Zoom.shared.zoomed }, "starts with the whole picture")
                onMain { Zoom.shared.toggle() }
                check(wait(5) { Zoom.shared.percent == 100 }, "Z gives 100 % (\(onMain { Zoom.shared.percent }) %, scale \(onMain { Zoom.shared.scale }))")
                check(wait(15) { Zoom.shared.view?.fullLoaded == true }, "all pixels loaded")
                onMain { Zoom.shared.step(1.5) }
                check(wait(5) { Zoom.shared.percent == 150 }, "+ zooms in (\(onMain { Zoom.shared.percent }) %)")
                onMain { Zoom.shared.view?.zoom(by: 1 / 1.5, at: nil); cam.step(1) }
                usleep(400_000)
                check(wait(15) { cam.shownPhoto != nil && Zoom.shared.view?.fullLoaded == true && Zoom.shared.percent == 100 }, "next picture keeps the zoom (\(onMain { Zoom.shared.percent }) %)")
                if env["A7TETHER_SNAPSHOT"] == nil {
                    onMain { Zoom.shared.toggle() }
                    check(wait(5) { !Zoom.shared.zoomed }, "Z goes back to the whole picture")
                    onMain { Zoom.shared.toggle(); cam.backToLive() }
                    usleep(500_000)
                    check(onMain { !Zoom.shared.zoomed }, "leaving the picture resets the zoom")
                }
            }
            if mode == "ghost" { GhostSelfTest.run(cam, check: check, wait: wait, picture: windowPicture) }
            if mode == "peaking" { PeakingSelfTest.run(cam, check: check, wait: wait, picture: windowPicture) }  // PeakingSelfTest.swift
            if mode == "update" { UpdateSelfTest.run(cam, check: check, wait: wait, picture: windowPicture) }  // UpdateSelfTest.swift
            if env["A7TETHER_UPDATE_URL"] == nil {
                check(onMain { UpdateCheck.shared.requests == 0 && !UpdateCheck.shared.timerRunning }, "no update check in a self-test that does not ask for one")
            }
            if let path = env["A7TETHER_SNAPSHOT"] {
                usleep(1_500_000)
                let ok: Bool = onMain {
                    MainActor.assumeIsolated {
                        let r = ImageRenderer(content: RootView().frame(width: 1300, height: 760))
                        r.scale = 1
                        guard let tiff = r.nsImage?.tiffRepresentation,
                              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
                        else { return false }
                        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
                    }
                }
                check(ok, "window rendered to \(path)")
                // The real window too: ImageRenderer leaves out scrolling content such as the day overview.
                onMain { windowPicture(path.replacingOccurrences(of: ".png", with: "-window.png")) }
            }
            log("DONE failures=\(failures)")
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var sigterm: DispatchSourceSignal?
    private var mainClose: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A plain "kill" skips applicationWillTerminate; stop live view cleanly anyway.
        signal(SIGPIPE, SIG_IGN)  // writing to a helper that has just stopped
        signal(SIGTERM, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        s.setEventHandler { Camera.shared.shutdown { exit(0) } }
        s.resume()
        sigterm = s
        UpdateCheck.shared.start()  // once a day, never in a self-test unless it asks (UpdateCheck.swift)
        // Closing the last main window quits, as before Klientvisning: close the client window with it.
        mainClose = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { n in
            func main(_ w: NSWindow) -> Bool { !(w is ClientNSWindow) && !(w is NSPanel) && w.sheetParent == nil && w.isVisible }
            guard let w = n.object as? NSWindow, main(w), !NSApp.windows.contains(where: { $0 !== w && main($0) }) else { return }
            ClientDisplay.shared.close()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Camera.shared.shutdown { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

@main
struct OpenTetherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        WindowGroup(appName) {
            RootView().onAppear { Camera.shared.start() }
        }
        .commands {
            ClientCommands()
            UpdateCommands()  // UpdateCheck.swift
        }
    }
}
